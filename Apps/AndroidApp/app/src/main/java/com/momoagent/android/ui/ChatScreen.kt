package com.momoagent.android.ui

import android.Manifest
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.net.Uri
import android.os.Build
import android.provider.OpenableColumns
import android.provider.Settings as AndroidSettings
import android.util.Base64
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.ContextCompat
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.core.animateIntOffsetAsState
import androidx.compose.animation.core.snap
import androidx.compose.animation.core.spring
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.CameraAlt
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.ChevronRight
import androidx.compose.material.icons.filled.Computer
import androidx.compose.material.icons.filled.Description
import androidx.compose.material.icons.filled.Handyman
import androidx.compose.material.icons.filled.Mic
import androidx.compose.material.icons.filled.PhotoLibrary
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.filled.Stop
import androidx.compose.material.icons.filled.Sync
import androidx.compose.material.icons.outlined.Circle
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.layout.positionInWindow
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.core.content.FileProvider
import androidx.core.graphics.scale
import androidx.core.net.toUri
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.momoagent.android.R
import com.momoagent.android.capture.CaptureLiveState
import com.momoagent.android.data.AgentAttachment
import com.momoagent.android.data.AgentControl
import com.momoagent.android.data.AgentLink
import com.momoagent.android.data.AgentRun
import com.momoagent.android.data.ChatReplyReference
import com.momoagent.android.data.ChoiceRespondBody
import com.momoagent.android.data.ContextMemory
import com.momoagent.android.data.ConversationWork
import com.momoagent.android.data.normalizeMessageReaction
import com.momoagent.android.data.parseAgentLink
import com.momoagent.android.remote.AudioUploadState
import com.momoagent.android.remote.ConnectionState
import com.momoagent.android.remote.ContextStore
import com.momoagent.android.remote.ConversationState
import com.momoagent.android.remote.ConversationStore
import com.momoagent.android.remote.MemoryLinkResult
import com.momoagent.android.remote.RecordingLinkResult
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.text.DateFormat
import java.util.Date
import java.util.UUID
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject

@Composable
fun ChatScreen(
    store: ConversationStore,
    contextStore: ContextStore?,
    isTabActive: Boolean = true,
    pendingLink: String? = null,
    onLinkConsumed: (String) -> Unit = {},
    captureState: CaptureLiveState = CaptureLiveState(),
    uploadState: AudioUploadState = AudioUploadState(),
    onStartCapture: () -> Unit = {},
    onStopCapture: () -> Unit = {},
    onRetryUploads: () -> Unit = {},
    onSettings: () -> Unit,
    onOpenTranscripts: () -> Unit,
    onOpenMemory: (String?) -> Unit,
) {
    val palette = LocalMoMoPalette.current
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val state by store.screenState.collectAsStateWithLifecycle(initialValue = ConversationState())
    val density = LocalDensity.current
    val dark = androidx.compose.foundation.isSystemInDarkTheme()
    val reduceMotion = remember(context) {
        AndroidSettings.Global.getFloat(context.contentResolver, AndroidSettings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f
    }
    val statusBarDp = with(density) { WindowInsets.statusBars.getTop(this).toDp().value }
    var headerHeightPx by remember { mutableIntStateOf(0) }
    var parentPosition by remember { mutableStateOf<Offset?>(null) }
    var emptyAvatarPlaceholder by remember { mutableStateOf<AvatarPlaceholder?>(null) }
    var headerAvatarPlaceholder by remember { mutableStateOf<AvatarPlaceholder?>(null) }
    val measuredHeaderDp = with(density) { headerHeightPx.toDp().value.toDouble() }
    // The measured child excludes the status bar and the header's 4 dp vertical padding.
    val headerInset = if (headerHeightPx > 0) statusBarDp + 8.0 + measuredHeaderDp else statusBarDp + 108.0
    // Key strictly on transcript fields — never on state.draft or state.attachments — so typing triggers zero serialization.
    val frame = remember(
        store,
        context,
        state.messages,
        state.outgoing,
        state.runs,
        state.streaming,
        state.streamingTools,
        state.messageStates,
        state.messageFeedback,
        state.feedbackSyncEpoch,
        state.choiceStates,
        state.chatFeedbackSupported,
        state.loading,
        state.hasOlderMessages,
        state.loadingOlderMessages,
        state.olderMessagesError,
        dark,
        density.fontScale,
        reduceMotion,
        headerInset,
    ) {
        store.renderFrame(dark, density.fontScale.toDouble(), reduceMotion, headerInset, state) { context.getString(it) }
    }
    var showingStatus by rememberSaveable { mutableStateOf(false) }
    var showingTasks by rememberSaveable { mutableStateOf(false) }
    var showingAdd by rememberSaveable { mutableStateOf(false) }
    var showingDesktop by rememberSaveable { mutableStateOf(false) }
    val voiceRecorder = rememberVoiceClipSession()
    val recordingVoice = voiceRecorder.recording
    var voiceError by remember { mutableStateOf<String?>(null) }
    var pendingCameraPath by rememberSaveable { mutableStateOf<String?>(null) }
    var attachmentFailure by remember { mutableStateOf<String?>(null) }
    var preview by remember { mutableStateOf<AgentAttachment?>(null) }
    var copyBubble by remember { mutableStateOf<PressedBubbleInfo?>(null) }
    var previewAction by remember { mutableStateOf("preview") }
    var linkRecording by remember { mutableStateOf<RecordingLinkResult.Found?>(null) }
    var linkMemory by remember { mutableStateOf<ContextMemory?>(null) }
    var linkFailure by remember { mutableStateOf<LinkFailure?>(null) }
    val isEmpty = state.messages.isEmpty() && state.outgoing.isEmpty()
    val avatarActive = isTabActive && !showingStatus && !showingTasks && !showingAdd && !showingDesktop &&
        !recordingVoice && copyBubble == null && preview == null && attachmentFailure == null &&
        linkRecording == null && linkMemory == null && linkFailure == null &&
        state.providerNotice == null && !state.recordingReferenceFailure

    LaunchedEffect(isTabActive) {
        if (!isTabActive) voiceRecorder.cancel()
    }

    fun startVoiceCapture() {
        if (!isTabActive) return
        voiceError = null
        voiceRecorder.start(onFailure = { voiceError = context.getString(R.string.chat_voice_failed) }) { bytes ->
            if (bytes == null || bytes.isEmpty()) {
                voiceError = context.getString(R.string.chat_voice_too_short)
            } else {
                scope.launch {
                    withContext(Dispatchers.IO) { store.dictateAudio(bytes) }.onFailure {
                        voiceError = context.getString(R.string.chat_voice_failed)
                    }
                }
            }
        }
    }

    val audioPermissionLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestPermission(),
    ) { granted ->
        if (granted) startVoiceCapture()
        else voiceError = context.getString(R.string.chat_voice_permission_denied)
    }

    fun onMicTap() {
        if (state.dictating) return
        if (recordingVoice) {
            voiceRecorder.finish()
            return
        }
        val granted = ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) ==
            PackageManager.PERMISSION_GRANTED
        if (granted) startVoiceCapture() else audioPermissionLauncher.launch(Manifest.permission.RECORD_AUDIO)
    }
    var settled by remember { mutableStateOf(false) }
    var previousBusy by remember { mutableStateOf(state.busy) }
    LaunchedEffect(state.busy) {
        if (state.busy) {
            settled = false
        } else if (previousBusy) {
            settled = true
            delay(1_700)
            settled = false
        }
        previousBusy = state.busy
    }
    val avatarExpression = when {
        state.connection == ConnectionState.Connecting || state.connection == ConnectionState.Retrying -> "connecting"
        state.busy -> "working"
        settled -> "settled"
        else -> "present"
    }
    val avatarTarget = if (isEmpty) {
        emptyAvatarPlaceholder?.target(parentPosition, 144.dp)
            ?: headerAvatarPlaceholder?.target(parentPosition, 72.dp)
    } else {
        headerAvatarPlaceholder?.target(parentPosition, 72.dp)
            ?: emptyAvatarPlaceholder?.target(parentPosition, 144.dp)
    }

    fun openAgentLink(value: String) {
        when (val link = parseAgentLink(value)) {
            is AgentLink.Web -> {
                runCatching { context.startActivity(Intent(Intent.ACTION_VIEW, link.url.toUri())) }
                    .onFailure {
                        linkFailure = LinkFailure(
                            context.getString(R.string.link_web_failed),
                            LinkFailureKind.Web,
                        )
                    }
            }
            is AgentLink.Recording -> {
                val store = contextStore
                if (store == null) {
                    linkFailure = LinkFailure(
                        context.getString(R.string.link_requires_mac),
                        LinkFailureKind.Source,
                    )
                    return
                }
                scope.launch {
                    when (val result = store.resolveRecordingLink(link.link)) {
                        is RecordingLinkResult.Found -> linkRecording = result
                        RecordingLinkResult.Missing -> linkFailure = LinkFailure(
                            context.getString(R.string.link_source_missing),
                            LinkFailureKind.Source,
                        )
                        RecordingLinkResult.Changed -> linkFailure = LinkFailure(
                            context.getString(R.string.link_source_changed),
                            LinkFailureKind.Source,
                        )
                        is RecordingLinkResult.Failed -> linkFailure = LinkFailure(
                            context.getString(R.string.link_open_failed),
                            LinkFailureKind.Source,
                        )
                    }
                }
            }
            is AgentLink.Memory -> {
                val store = contextStore
                if (store == null) {
                    linkFailure = LinkFailure(
                        context.getString(R.string.link_requires_mac),
                        LinkFailureKind.Memory,
                    )
                    return
                }
                scope.launch {
                    when (val result = store.resolveMemoryLink(link.path)) {
                        is MemoryLinkResult.Found -> linkMemory = result.memory
                        MemoryLinkResult.Missing -> linkFailure = LinkFailure(
                            context.getString(R.string.link_memory_missing),
                            LinkFailureKind.Memory,
                        )
                        is MemoryLinkResult.Failed -> linkFailure = LinkFailure(
                            context.getString(R.string.link_open_failed),
                            LinkFailureKind.Memory,
                        )
                    }
                }
            }
            AgentLink.Unavailable -> linkFailure = LinkFailure(
                context.getString(R.string.link_unavailable),
                LinkFailureKind.Web,
            )
        }
    }

    LaunchedEffect(isTabActive, pendingLink) {
        if (isTabActive && pendingLink != null) {
            linkRecording = null
            linkMemory = null
            linkFailure = null
            openAgentLink(pendingLink)
            onLinkConsumed(pendingLink)
        }
    }

    fun addImages(uris: List<Uri>, cleanupFiles: List<File> = emptyList()) {
        if (uris.isEmpty()) {
            if (cleanupFiles.isNotEmpty()) {
                scope.launch(Dispatchers.IO) { cleanupFiles.forEach { runCatching { it.delete() } } }
            }
            return
        }
        if (store.state.value.attachments.size + uris.size > AgentAttachment.MAX_ATTACHMENT_COUNT) {
            attachmentFailure = context.getString(R.string.chat_attachment_limit)
            if (cleanupFiles.isNotEmpty()) {
                scope.launch(Dispatchers.IO) { cleanupFiles.forEach { runCatching { it.delete() } } }
            }
            return
        }
        scope.launch {
            try {
                for (uri in uris) {
                    if (store.state.value.attachments.size >= AgentAttachment.MAX_ATTACHMENT_COUNT) {
                        attachmentFailure = context.getString(R.string.chat_attachment_limit)
                        break
                    }
                    val result = withContext(Dispatchers.IO) { runCatching { imageAttachment(context, uri) } }
                    result.onSuccess { item ->
                        if (!store.addAttachment(item)) {
                            val resId = if (store.state.value.attachments.size >= AgentAttachment.MAX_ATTACHMENT_COUNT) {
                                R.string.chat_attachment_limit
                            } else {
                                R.string.chat_attachment_invalid
                            }
                            attachmentFailure = context.getString(resId)
                        }
                    }.onFailure { attachmentFailure = context.getString(R.string.chat_attachment_invalid) }
                }
            } finally {
                if (cleanupFiles.isNotEmpty()) {
                    withContext(Dispatchers.IO) { cleanupFiles.forEach { runCatching { it.delete() } } }
                }
            }
        }
    }

    fun addDocument(uri: Uri) {
        if (store.state.value.attachments.size >= AgentAttachment.MAX_ATTACHMENT_COUNT) {
            attachmentFailure = context.getString(R.string.chat_attachment_limit)
            return
        }
        scope.launch {
            val result = withContext(Dispatchers.IO) { runCatching { documentAttachment(context, uri) } }
            result.onSuccess { item ->
                if (!store.addAttachment(item)) {
                    val resId = if (store.state.value.attachments.size >= AgentAttachment.MAX_ATTACHMENT_COUNT) {
                        R.string.chat_attachment_limit
                    } else {
                        R.string.chat_attachment_invalid
                    }
                    attachmentFailure = context.getString(resId)
                }
            }.onFailure { attachmentFailure = context.getString(R.string.chat_attachment_invalid) }
        }
    }

    val photoLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.PickMultipleVisualMedia(AgentAttachment.MAX_ATTACHMENT_COUNT),
    ) { uris ->
        addImages(uris)
    }
    val cameraLauncher = rememberLauncherForActivityResult(ActivityResultContracts.TakePicture()) { saved ->
        val path = pendingCameraPath
        pendingCameraPath = null
        val photoFile = path?.let(::File)
        if (saved && photoFile != null && photoFile.isFile) {
            val uri = runCatching {
                FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", photoFile)
            }.getOrNull()
            if (uri != null) {
                addImages(listOf(uri), cleanupFiles = listOf(photoFile))
            } else {
                scope.launch(Dispatchers.IO) { runCatching { photoFile.delete() } }
            }
        } else if (photoFile != null) {
            scope.launch(Dispatchers.IO) { runCatching { photoFile.delete() } }
        }
    }
    fun launchCamera() {
        scope.launch {
            var createdFile: File? = null
            try {
                val (photoFile, uri) = withContext(Dispatchers.IO) {
                    val dir = File(context.cacheDir, "camera")
                    check(dir.mkdirs() || dir.isDirectory)
                    val file = File(dir, "capture-${System.currentTimeMillis()}.jpg")
                    file to FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file)
                }
                createdFile = photoFile
                pendingCameraPath = photoFile.absolutePath
                cameraLauncher.launch(uri)
            } catch (error: kotlinx.coroutines.CancellationException) {
                createdFile?.let { f -> withContext(Dispatchers.IO) { runCatching { f.delete() } } }
                throw error
            } catch (_: Exception) {
                pendingCameraPath = null
                createdFile?.let { f -> withContext(Dispatchers.IO) { runCatching { f.delete() } } }
                attachmentFailure = context.getString(R.string.chat_attachment_invalid)
            }
        }
    }
    val cameraPermissionLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestPermission(),
    ) { granted ->
        if (granted) launchCamera()
        else attachmentFailure = context.getString(R.string.scanner_permission)
    }
    val documentLauncher = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
        uri?.let(::addDocument)
    }

    val onEvent: (String, JSONObject) -> Unit = remember(isTabActive, store, context, contextStore, onOpenTranscripts) {
        event@{ type, value ->
            if (!isTabActive) return@event
            when (type) {
                "readingPosition" -> {
                    store.saveReadingPosition(value.toString())
                    val visibleArray = value.optJSONArray("visibleMessageIDs")
                    if (visibleArray != null && visibleArray.length() > 0) {
                        val ids = buildList {
                            for (i in 0 until visibleArray.length()) {
                                visibleArray.optString(i).takeIf { it.isNotBlank() }?.let(::add)
                            }
                        }
                        store.markVisibleMessagesRead(ids)
                    }
                }
                "link" -> value.optString("value").takeIf { it.isNotBlank() }?.let(::openAgentLink)
                "copy" -> value.optString("value").takeIf { it.isNotBlank() }?.let { copyText(context, it) }
                "retryMessage" -> {
                    val turnID = value.optString("turnID")
                    if (turnID.isNotBlank()) {
                        if (store.reselectRecording(turnID)) {
                            onOpenTranscripts()
                        } else {
                            store.retry(turnID)
                        }
                    }
                }
                "loadOlder" -> {
                    val sid = value.optString("sessionID")
                    if (sid.isBlank() || sid == store.connection.assistantID) {
                        store.loadOlderMessages()
                    }
                }
                "quickReply" -> {
                    val sid = value.optString("sessionID")
                    val text = value.optString("text").trim()
                    if (text.isNotEmpty() && text.toByteArray(Charsets.UTF_8).size <= 16_384 && (sid.isBlank() || sid == store.connection.assistantID)) {
                        store.sendQuickReply(text)
                    }
                }
                "messageFeedback" -> {
                    val sid = value.optString("sessionID")
                    val messageID = value.optString("messageID")
                    if (sid == store.connection.assistantID &&
                        messageID.isNotEmpty() &&
                        store.state.value.messages.any { it.id == messageID && it.role == "assistant" }
                    ) {
                        val rawReaction = if (value.isNull("reaction")) null else value.optString("reaction").trim().takeIf { it.isNotEmpty() }
                        if (rawReaction == null) {
                            store.setMessageFeedback(messageID, null)
                        } else {
                            normalizeMessageReaction(rawReaction)?.let { store.setMessageFeedback(messageID, it) }
                        }
                    }
                }
                "choiceDecision" -> {
                    val sid = value.optString("sessionID")
                    val messageID = value.optString("messageID")
                    val cardKey = value.optString("cardKey")
                    val disposition = value.optString("disposition")
                    if (sid == store.connection.assistantID &&
                        messageID.isNotEmpty() &&
                        cardKey.isNotEmpty() &&
                        disposition in setOf("proceed", "decline", "defer") &&
                        store.state.value.messages.any { it.id == messageID && it.role == "assistant" }
                    ) {
                        fun stringList(key: String): List<String> {
                            val arr = value.optJSONArray(key) ?: return emptyList()
                            return (0 until arr.length()).mapNotNull { idx -> arr.optString(idx).takeIf { it.isNotEmpty() } }
                        }
                        val operationID = UUID.randomUUID().toString().lowercase()
                        store.respondToChoice(
                            ChoiceRespondBody(
                                operationID = operationID,
                                messageID = messageID,
                                cardKey = cardKey,
                                cardID = value.optString("cardID"),
                                cardKind = value.optString("cardKind", "choice"),
                                cardTopic = value.optString("cardTopic"),
                                cardTitle = value.optString("cardTitle"),
                                disposition = disposition,
                                selectedOptionIDs = stringList("selectedOptionIDs"),
                                selectedLabels = stringList("selectedLabels"),
                                unselectedLabels = stringList("unselectedLabels"),
                                replyText = value.optString("replyText"),
                                reason = value.optString("reason"),
                                sendReply = value.optBoolean("sendReply", disposition == "proceed"),
                                updateReason = value.optBoolean("updateReason", false),
                            ),
                        )
                    }
                }
                "attachment" -> {
                    val id = value.optString("attachmentID")
                    val action = value.optString("action").ifBlank { "preview" }
                    findAttachment(store.state.value, id)?.let {
                        previewAction = action
                        preview = it
                    }
                }
                "replyToMessage" -> {
                    val sid = value.optString("sessionID")
                    val messageID = value.optString("messageID").trim()
                    val role = value.optString("role", "assistant").ifBlank { "assistant" }
                    val excerpt = value.optString("text").trim()
                    if ((sid.isBlank() || sid == store.connection.assistantID) && messageID.isNotEmpty() && excerpt.isNotEmpty()) {
                        store.setReplyTo(ChatReplyReference(messageID = messageID, role = role, excerpt = excerpt))
                    }
                }
                "openWorkDetail" -> {
                    val sid = value.optString("sessionID")
                    val workID = value.optString("workID").trim()
                    if ((sid.isBlank() || sid == store.connection.assistantID) && workID.isNotEmpty()) {
                        store.openWorkDetail(workID)
                    }
                }
            }
        }
    }

    Box(modifier = Modifier.fillMaxSize()) {
        Column(Modifier.fillMaxSize()) {
            Box(
                Modifier.fillMaxWidth().weight(1f).onGloballyPositioned { coords ->
                    val position = coords.positionInWindow()
                    if (position != parentPosition) parentPosition = position
                },
            ) {
                if (isEmpty) {
                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .statusBarsPadding()
                            .padding(horizontal = 12.dp, vertical = 4.dp),
                    ) {
                        GlassIconButton(
                            icon = Icons.Filled.Settings,
                            label = stringResource(R.string.chat_settings),
                            onClick = onSettings,
                            modifier = Modifier.align(Alignment.CenterStart),
                        )
                        Row(
                            modifier = Modifier.align(Alignment.CenterEnd),
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            GlassTasksButton(state.works.size, onClick = { showingTasks = true })
                            GlassIconButton(
                                icon = Icons.Filled.Computer,
                                label = stringResource(R.string.chat_desktop),
                                onClick = { showingDesktop = true },
                            )
                        }
                    }
                    Column(
                        modifier = Modifier
                            .align(Alignment.Center)
                            .padding(top = 24.dp),
                        horizontalAlignment = Alignment.CenterHorizontally,
                    ) {
                        Box(
                            Modifier.size(144.dp).onGloballyPositioned { coords ->
                                val next = AvatarPlaceholder(
                                    position = coords.positionInWindow(),
                                    size = with(density) { coords.size.width.toDp() },
                                )
                                if (next != emptyAvatarPlaceholder) emptyAvatarPlaceholder = next
                            },
                        )
                        Spacer(Modifier.height(6.dp))
                        BrandWordmark("MoMoWordmark", height = 22.dp)
                        if (state.loading) {
                            Spacer(Modifier.height(20.dp))
                            CircularProgressIndicator(modifier = Modifier.size(20.dp), strokeWidth = 2.dp, color = palette.muted)
                        }
                    }
                } else {
                    ChatWebView(
                        frame = frame,
                        onEvent = onEvent,
                        onLongPressBubble = { copyBubble = it },
                        modifier = Modifier.fillMaxSize(),
                    )
                    Box(
                        modifier = Modifier
                            .align(Alignment.TopCenter)
                            .fillMaxWidth()
                            .height((headerInset + 24.0).toFloat().dp)
                            .background(
                                Brush.verticalGradient(
                                    listOf(
                                        palette.canvas.copy(alpha = 0.97f),
                                        palette.canvas.copy(alpha = 0.78f),
                                        Color.Transparent,
                                    ),
                                ),
                            ),
                    )
                    ChatHeader(
                        state = state,
                        onSettings = onSettings,
                        onTasks = { showingTasks = true },
                        onDesktop = { showingDesktop = true },
                        onMeasured = { headerHeightPx = it },
                        onAvatarPlaceholder = { position, size ->
                            val next = AvatarPlaceholder(position, size)
                            if (next != headerAvatarPlaceholder) headerAvatarPlaceholder = next
                        },
                        modifier = Modifier
                            .align(Alignment.TopCenter)
                            .fillMaxWidth()
                            .statusBarsPadding()
                            .padding(horizontal = 10.dp, vertical = 4.dp),
                    )
                }

                avatarTarget?.let { target ->
                    val dpSpec = if (reduceMotion) {
                        snap<Dp>()
                    } else {
                        spring<Dp>(dampingRatio = Spring.DampingRatioNoBouncy, stiffness = 500f)
                    }
                    val offsetSpec = if (reduceMotion) {
                        snap<IntOffset>()
                    } else {
                        spring<IntOffset>(dampingRatio = Spring.DampingRatioNoBouncy, stiffness = 500f)
                    }
                    val animatedSize by animateDpAsState(target.size, dpSpec, label = "avatar-size")
                    val animatedHeight by animateDpAsState(target.layoutHeight, dpSpec, label = "avatar-height")
                    val animatedOffset by animateIntOffsetAsState(target.offset, offsetSpec, label = "avatar-offset")
                    Box(
                        modifier = Modifier
                            .offset { animatedOffset }
                            .width(animatedSize)
                            .height(animatedHeight),
                    ) {
                        AvatarView(
                            size = animatedSize,
                            expression = avatarExpression,
                            active = avatarActive,
                            conversationID = state.conversationID.ifBlank { store.connection.assistantID },
                            modifier = Modifier.align(Alignment.TopCenter),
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
                }
            }
            ChatBanners(
                state = state,
                onRefresh = store::refresh,
                onDismiss = store::dismissFailure,
                onDismissStall = store::dismissHostStall,
                onSettings = onSettings,
            )
            PendingControlCards(
                state = state,
                onRespond = store::respondControl,
                onResolveUnknown = store::resolveUnknown,
                onRetryReport = store::retryWorkReport,
                onOpenDesktop = { showingDesktop = true },
            )
            if (recordingVoice || state.dictating) {
                GlassSurface(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 16.dp, vertical = 4.dp),
                    shape = RoundedCornerShape(16.dp),
                ) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = 14.dp, vertical = 8.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        if (state.dictating) {
                            CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp, color = palette.ink)
                            Text(
                                text = stringResource(R.string.chat_voice_transcribing),
                                style = MoMoType.caption,
                                color = palette.ink,
                                modifier = Modifier.weight(1f),
                            )
                        } else {
                            Box(Modifier.size(8.dp).background(palette.failure, CircleShape))
                            Text(
                                text = stringResource(R.string.chat_voice_recording),
                                style = MoMoType.caption,
                                color = palette.ink,
                                modifier = Modifier.weight(1f),
                            )
                            TextButton(onClick = {
                                voiceRecorder.cancel()
                            }) {
                                Text(stringResource(R.string.settings_cancel), style = MoMoType.caption, color = palette.muted)
                            }
                            TextButton(onClick = { voiceRecorder.finish() }) {
                                Text(stringResource(R.string.chat_voice_done), style = MoMoType.caption, color = palette.ink)
                            }
                        }
                    }
                }
            }
            Composer(
                store = store,
                attachments = state.attachments,
                replyTo = state.replyTo,
                onClearReplyTo = store::clearReplyTo,
                onDraftChange = store::setDraft,
                onAdd = { showingAdd = true },
                onRemove = store::removeAttachment,
                onPreview = {
                    previewAction = "preview"
                    preview = it
                },
                onSend = store::send,
                onMic = { onMicTap() },
            )
        }

    }

    // Dialogs use separate windows and are not hidden by the tab layout.
    if (!isTabActive) return

    if (showingStatus) {
        CaptureStatusDialog(
            status = state.connection,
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

    if (showingAdd) {
        GlassDialog(
            onDismiss = { showingAdd = false },
            title = stringResource(R.string.attachment_title),
        ) {
            Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                TextButton(onClick = {
                    showingAdd = false
                    val granted = ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) ==
                        PackageManager.PERMISSION_GRANTED
                    if (granted) launchCamera() else cameraPermissionLauncher.launch(Manifest.permission.CAMERA)
                }) {
                    Icon(Icons.Filled.CameraAlt, null, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.width(8.dp))
                    Text(stringResource(R.string.attachment_camera), style = MoMoType.body)
                }
                TextButton(onClick = {
                    showingAdd = false
                    photoLauncher.launch(
                        PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly),
                    )
                }) {
                    Icon(Icons.Filled.PhotoLibrary, null, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.width(8.dp))
                    Text(stringResource(R.string.attachment_photos), style = MoMoType.body)
                }
                TextButton(onClick = {
                    showingAdd = false
                    documentLauncher.launch(arrayOf("*/*"))
                }) {
                    Icon(Icons.Filled.Description, null, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.width(8.dp))
                    Text(stringResource(R.string.attachment_files), style = MoMoType.body)
                }
            }
        }
    }

    attachmentFailure?.let { failure ->
        GlassDialog(
            onDismiss = { attachmentFailure = null },
            title = stringResource(R.string.attachment_title),
        ) {
            Text(failure)
        }
    }

    preview?.let { item ->
        RichAttachmentPreview(
            attachment = item,
            action = previewAction,
            loadRemoteBytes = { store.resolveAttachmentBytes(it) },
            onOpenLink = ::openAgentLink,
            onClose = {
                preview = null
                previewAction = "preview"
            },
        )
    }

    copyBubble?.let { bubble ->
        GlassDialog(
            onDismiss = { copyBubble = null },
            title = stringResource(R.string.chat_copy_title),
        ) {
            Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                if (bubble.copyText.isNotBlank()) {
                    TextButton(onClick = {
                        copyText(context, bubble.copyText)
                        copyBubble = null
                    }) {
                        Text(stringResource(R.string.chat_copy_message), style = MoMoType.body)
                    }
                }
                if (!bubble.codeText.isNullOrBlank()) {
                    TextButton(onClick = {
                        copyText(context, bubble.codeText)
                        copyBubble = null
                    }) {
                        Text(stringResource(R.string.chat_copy_code), style = MoMoType.body)
                    }
                }
            }
        }
    }

    if (showingTasks) {
        LaunchedEffect(Unit) { store.loadWorksOverview() }
        TasksDialog(
            store = store,
            state = state,
            onPreviewAttachment = { att ->
                showingTasks = false
                previewAction = "preview"
                preview = att
            },
            onDismiss = {
                store.closeWorkDetail()
                showingTasks = false
            },
        )
    }

    linkRecording?.let { found ->
        RecordingLinkDialog(
            found = found,
            onOpen = {
                linkRecording = null
                contextStore?.openSource(found.source, found.window)
                onOpenTranscripts()
            },
            onClose = { linkRecording = null },
        )
    }

    linkMemory?.let { memory ->
        MemoryNoteDialog(
            memory = memory,
            onOpenInTab = {
                linkMemory = null
                onOpenMemory(memory.path)
            },
            onClose = { linkMemory = null },
        )
    }

    linkFailure?.let { failure ->
        LinkFailureDialog(
            failure = failure,
            onOpenTranscripts = {
                linkFailure = null
                onOpenTranscripts()
            },
            onOpenMemory = {
                linkFailure = null
                onOpenMemory(null)
            },
            onClose = { linkFailure = null },
        )
    }

    if (showingDesktop) {
        DesktopScreen(store = store, onClose = { showingDesktop = false })
    }

    voiceError?.let { error ->
        GlassDialog(
            onDismiss = { voiceError = null },
            title = stringResource(R.string.chat_voice),
        ) {
            Text(error, color = palette.muted)
        }
    }

    state.providerNotice?.let { notice ->
        GlassDialog(
            onDismiss = { store.dismissProviderNotice() },
            title = notice.title.ifBlank { notice.providerLabel },
        ) {
            Text(notice.message, color = palette.muted)
        }
    }

    if (state.recordingReferenceFailure) {
        GlassDialog(
            onDismiss = store::dismissRecordingReferenceFailure,
            title = stringResource(R.string.recording_reference_failed_title),
        ) {
            Text(stringResource(R.string.recording_reference_changed), color = palette.muted)
        }
    }
}

@Composable
private fun ChatHeader(
    state: ConversationState,
    onSettings: () -> Unit,
    onTasks: () -> Unit,
    onDesktop: () -> Unit,
    onMeasured: (Int) -> Unit,
    onAvatarPlaceholder: (Offset, Dp) -> Unit,
    modifier: Modifier = Modifier,
) {
    val density = LocalDensity.current
    Box(modifier = modifier.onSizeChanged { onMeasured(it.height) }) {
        Row(
            modifier = Modifier.align(Alignment.TopStart).height(72.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            GlassIconButton(
                icon = Icons.Filled.Settings,
                label = stringResource(R.string.chat_settings),
                onClick = onSettings,
            )
        }
        Column(
            modifier = Modifier.align(Alignment.TopCenter),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            Box(
                Modifier.height(72.dp).width(84.dp).onGloballyPositioned { coords ->
                    onAvatarPlaceholder(
                        coords.positionInWindow(),
                        with(density) { coords.size.width.toDp() },
                    )
                },
            )
            Spacer(Modifier.height(6.dp))
            BrandWordmark("MoMoWordmark", height = 14.dp)
            Spacer(Modifier.height(8.dp))
        }
        Row(
            modifier = Modifier.align(Alignment.TopEnd).height(72.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            GlassTasksButton(state.works.size, onTasks)
            GlassIconButton(
                icon = Icons.Filled.Computer,
                label = stringResource(R.string.chat_desktop),
                onClick = onDesktop,
            )
        }
    }
}

@Composable
fun CaptureStatusBadge(
    captureState: CaptureLiveState = CaptureLiveState(),
    uploadState: AudioUploadState = AudioUploadState(),
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val palette = LocalMoMoPalette.current
    val label = stringResource(R.string.chat_capture_badge)
    val dotColor = when {
        captureState.isRecording -> palette.success
        uploadState.lastError != null -> palette.failure
        uploadState.isUploading || uploadState.pendingCount > 0 || uploadState.macQueuePending > 0 -> WatchPending
        else -> palette.muted
    }
    Box(
        modifier = modifier
            .size(48.dp)
            .clickable(
                interactionSource = remember { MutableInteractionSource() },
                indication = null,
                role = Role.Button,
                onClickLabel = label,
                onClick = onClick,
            )
            .semantics { contentDescription = label },
        contentAlignment = Alignment.Center,
    ) {
        GlassSurface(
            modifier = Modifier.height(24.dp),
            shape = CircleShape,
            contentPadding = PaddingValues(horizontal = 8.dp),
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(3.dp),
            ) {
                Icon(
                    Icons.Filled.Mic,
                    contentDescription = null,
                    tint = if (captureState.isRecording) palette.success else palette.ink,
                    modifier = Modifier.size(14.dp),
                )
                Box(Modifier.size(6.dp).background(dotColor, CircleShape))
            }
        }
    }
}

private val WatchPending = Color(0xFFE0A63A)

@Composable
fun CaptureStatusDialog(
    status: ConnectionState,
    captureState: CaptureLiveState = CaptureLiveState(),
    uploadState: AudioUploadState = AudioUploadState(),
    onStartCapture: () -> Unit = {},
    onStopCapture: () -> Unit = {},
    onRetryUploads: () -> Unit = {},
    onOpenTranscripts: () -> Unit,
    onSettings: () -> Unit,
    onClose: () -> Unit,
) {
    val palette = LocalMoMoPalette.current
    val context = LocalContext.current
    var permissionDenied by remember { mutableStateOf(false) }

    val permissionsLauncher = rememberLauncherForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions(),
    ) { grants ->
        val micGranted = grants[Manifest.permission.RECORD_AUDIO] == true ||
            ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
        if (micGranted) {
            permissionDenied = false
            onStartCapture()
        } else {
            permissionDenied = true
        }
    }

    fun requestStartRecording() {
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
        if (needed.isEmpty()) {
            permissionDenied = false
            onStartCapture()
        } else {
            permissionsLauncher.launch(needed.toTypedArray())
        }
    }

    GlassDialog(
        onDismiss = onClose,
        title = stringResource(R.string.chat_capture_status),
    ) {
        Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Icon(
                    imageVector = if (captureState.isRecording) Icons.Filled.Mic else Icons.Filled.Mic,
                    contentDescription = null,
                    tint = if (captureState.isRecording) palette.success else palette.ink,
                    modifier = Modifier.size(20.dp),
                )
                Text(
                    text = stringResource(
                        if (captureState.isRecording) R.string.capture_status_recording
                        else R.string.capture_status_idle,
                    ),
                    style = MoMoType.section,
                    color = palette.ink,
                )
                Spacer(Modifier.weight(1f))
                Box(
                    Modifier
                        .size(8.dp)
                        .background(
                            if (captureState.isRecording) palette.success else palette.muted,
                            CircleShape,
                        ),
                )
            }

            if (captureState.isRecording) {
                Text(
                    text = stringResource(R.string.capture_status_recording_body, captureState.chunksSealed),
                    style = MoMoType.metadata,
                    color = palette.muted,
                )
                androidx.compose.material3.OutlinedButton(
                    onClick = onStopCapture,
                    shape = CircleShape,
                    modifier = Modifier.fillMaxWidth().height(48.dp),
                ) {
                    Text(stringResource(R.string.capture_stop), style = MoMoType.body, color = palette.failure)
                }
            } else {
                Text(
                    text = stringResource(R.string.capture_status_idle_body),
                    style = MoMoType.metadata,
                    color = palette.muted,
                )
                ClientPrimaryButton(
                    title = stringResource(R.string.capture_start),
                    onClick = ::requestStartRecording,
                )
            }

            if (permissionDenied) {
                Text(
                    text = stringResource(R.string.chat_voice_permission_denied),
                    style = MoMoType.metadata,
                    color = palette.failure,
                )
            }
            captureState.error?.let { err ->
                Text(text = err, style = MoMoType.metadata, color = palette.failure)
            }

            if (uploadState.pendingCount > 0 || uploadState.isUploading || uploadState.macQueuePending > 0 || uploadState.lastError != null) {
                HorizontalDivider(color = palette.line)
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    if (uploadState.isUploading) {
                        CircularProgressIndicator(Modifier.size(14.dp), strokeWidth = 2.dp, color = palette.ink)
                    } else {
                        Icon(Icons.Filled.Sync, contentDescription = null, tint = palette.muted, modifier = Modifier.size(16.dp))
                    }
                    Text(
                        text = when {
                            uploadState.isUploading -> stringResource(R.string.capture_sync_uploading, uploadState.pendingCount)
                            uploadState.pendingCount > 0 -> stringResource(R.string.capture_sync_pending, uploadState.pendingCount)
                            uploadState.macQueuePending > 0 -> stringResource(R.string.capture_sync_transcribing, uploadState.macQueuePending)
                            else -> stringResource(R.string.capture_sync_retry_hint)
                        },
                        style = MoMoType.metadata,
                        color = if (uploadState.lastError != null) palette.failure else palette.ink,
                        modifier = Modifier.weight(1f),
                    )
                    if (!uploadState.isUploading && (uploadState.pendingCount > 0 || uploadState.lastError != null)) {
                        TextButton(onClick = onRetryUploads) {
                            Text(stringResource(R.string.chat_retry), style = MoMoType.caption)
                        }
                    }
                }
                uploadState.lastError?.let { err ->
                    Text(text = err, style = MoMoType.caption, color = palette.failure)
                }
            }

            HorizontalDivider(color = palette.line)
            Text(stringResource(R.string.chat_mac_connection), style = MoMoType.caption, color = palette.muted)
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(
                    text = statusTitle(status),
                    style = MoMoType.menu,
                    color = palette.ink,
                    modifier = Modifier.weight(1f),
                )
                Box(Modifier.size(7.dp).background(connectionColor(status), CircleShape))
            }
            DialogAction(stringResource(R.string.chat_open_transcripts), onOpenTranscripts)
            DialogAction(stringResource(R.string.chat_status_settings), onSettings)
        }
    }
}

@Composable
private fun DialogAction(text: String, onClick: () -> Unit) {
    val palette = LocalMoMoPalette.current
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(14.dp))
            .clickable(onClick = onClick)
            .padding(vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(text, style = MoMoType.menu, color = palette.ink)
        Spacer(Modifier.weight(1f))
        Icon(Icons.Filled.ChevronRight, contentDescription = null, tint = palette.muted)
    }
}

@Composable
private fun statusTitle(status: ConnectionState): String = stringResource(
    when (status) {
        ConnectionState.Ready -> R.string.chat_status_ready
        ConnectionState.Connecting -> R.string.chat_status_connecting
        ConnectionState.Retrying -> R.string.chat_status_retrying
        ConnectionState.AuthenticationRequired -> R.string.chat_status_auth
        ConnectionState.Unavailable -> R.string.chat_status_unavailable
    },
)

@Composable
private fun connectionColor(status: ConnectionState): Color {
    val palette = LocalMoMoPalette.current
    return when (status) {
        ConnectionState.Ready -> palette.success
        ConnectionState.Connecting, ConnectionState.Retrying -> WatchPending
        ConnectionState.AuthenticationRequired, ConnectionState.Unavailable -> palette.failure
    }
}

@Composable
private fun TasksDialog(
    store: ConversationStore,
    state: ConversationState,
    onPreviewAttachment: (AgentAttachment) -> Unit = {},
    onDismiss: () -> Unit,
) {
    val palette = LocalMoMoPalette.current
    var selectedWork by remember { mutableStateOf<ConversationWork?>(null) }
    val overview = state.workOverview
    val allActive = overview?.active ?: state.works
    val allRecent = overview?.recent.orEmpty()
    val allSkipped = overview?.skipped.orEmpty()

    GlassDialog(
        onDismiss = {
            if (selectedWork != null) {
                selectedWork = null
                store.closeWorkDetail()
            } else {
                onDismiss()
            }
        },
        title = stringResource(if (selectedWork != null) R.string.chat_task_detail else R.string.chat_tasks),
        confirmLabel = stringResource(
            if (selectedWork != null) R.string.chat_task_back else R.string.chat_notice_ok,
        ),
        onConfirm = if (selectedWork != null) ({
            selectedWork = null
            store.closeWorkDetail()
        }) else null,
    ) {
        val currentWork = selectedWork
        if (currentWork != null) {
            TaskDetail(
                work = currentWork,
                detail = state.workDetail?.takeIf { it.id == currentWork.id },
                loading = state.workDetailLoading,
                onPreviewAttachment = onPreviewAttachment,
                onCancel = { store.cancelWork(currentWork) },
            )
        } else if (state.workOverviewLoading && allActive.isEmpty() && allRecent.isEmpty()) {
            Box(Modifier.fillMaxWidth().height(120.dp), contentAlignment = Alignment.Center) {
                CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp, color = palette.muted)
            }
        } else if (allActive.isEmpty() && allRecent.isEmpty() && allSkipped.isEmpty()) {
            Text(stringResource(R.string.chat_no_tasks), color = palette.muted)
        } else {
            LazyColumn(modifier = Modifier.height(320.dp)) {
                if (allActive.isNotEmpty()) {
                    item(key = "hdr-active") {
                        Text(
                            stringResource(R.string.chat_tasks_active),
                            style = MoMoType.caption,
                            color = palette.muted,
                            modifier = Modifier.padding(vertical = 6.dp),
                        )
                    }
                    items(allActive, key = { "a:${it.id}" }) { work ->
                        TaskRow(work) {
                            selectedWork = work
                            store.openWorkDetail(work.id)
                        }
                    }
                }
                if (allRecent.isNotEmpty()) {
                    item(key = "hdr-recent") {
                        Text(
                            stringResource(R.string.chat_tasks_recent),
                            style = MoMoType.caption,
                            color = palette.muted,
                            modifier = Modifier.padding(top = 12.dp, bottom = 6.dp),
                        )
                    }
                    items(allRecent, key = { "r:${it.id}" }) { work ->
                        TaskRow(work) {
                            selectedWork = work
                            store.openWorkDetail(work.id)
                        }
                    }
                }
                if (allSkipped.isNotEmpty()) {
                    item(key = "hdr-skipped") {
                        Text(
                            stringResource(R.string.chat_tasks_skipped),
                            style = MoMoType.caption,
                            color = palette.muted,
                            modifier = Modifier.padding(top = 12.dp, bottom = 6.dp),
                        )
                    }
                    items(allSkipped, key = { "s:${it.id}" }) { work ->
                        TaskRow(work) {
                            selectedWork = work
                            store.openWorkDetail(work.id)
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun TaskRow(work: ConversationWork, onClick: () -> Unit) {
    val palette = LocalMoMoPalette.current
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(12.dp))
            .clickable(onClick = onClick)
            .padding(horizontal = 4.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(3.dp),
        ) {
            Text(
                text = taskTitle(work),
                style = MoMoType.section,
                color = palette.ink,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            Text(
                text = taskHintLabel(taskHint(work)),
                style = MoMoType.metadata,
                color = palette.muted,
            )
        }
        Icon(Icons.Filled.ChevronRight, contentDescription = null, tint = palette.muted)
    }
    HorizontalDivider(color = palette.line)
}

@Composable
private fun TaskDetail(
    work: ConversationWork,
    detail: com.momoagent.android.data.ConversationWorkDetail?,
    loading: Boolean,
    onPreviewAttachment: (AgentAttachment) -> Unit = {},
    onCancel: () -> Unit,
) {
    val palette = LocalMoMoPalette.current
    Column(
        modifier = Modifier
            .heightIn(max = 420.dp)
            .verticalScroll(rememberScrollState()),
        verticalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        Text(detail?.title?.takeIf { it.isNotBlank() } ?: taskTitle(work), style = MoMoType.subheading, color = palette.ink)
        Text(detail?.statusLabel?.takeIf { it.isNotBlank() } ?: taskHintLabel(taskHint(work)), style = MoMoType.section, color = palette.ink)
        detail?.sourceTitle?.takeIf { it.isNotBlank() }?.let { src ->
            Text(src, style = MoMoType.caption, color = palette.muted)
        }
        detail?.attentionQuestion?.takeIf { it.isNotBlank() }?.let { question ->
            Surface(
                color = palette.failure.copy(alpha = 0.08f),
                shape = RoundedCornerShape(10.dp),
                modifier = Modifier.fillMaxWidth(),
            ) {
                Text(question, style = MoMoType.body, color = palette.ink, modifier = Modifier.padding(10.dp))
            }
        }
        val summary = detail?.summary?.takeIf { it.isNotBlank() } ?: work.summary?.takeIf { it.isNotBlank() }
        summary?.let {
            Text(it, style = MoMoType.body, color = palette.muted)
        }
        if (loading) {
            CircularProgressIndicator(Modifier.size(16.dp), strokeWidth = 2.dp, color = palette.muted)
        }
        if (detail != null && detail.todos.isNotEmpty()) {
            Text(stringResource(R.string.chat_task_todos), style = MoMoType.caption, color = palette.muted)
            detail.todos.forEach { todo ->
                val done = todo.status in setOf("completed", "done")
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Icon(
                        imageVector = if (done) Icons.Filled.CheckCircle else Icons.Outlined.Circle,
                        contentDescription = null,
                        tint = if (done) palette.success else palette.muted,
                        modifier = Modifier.size(14.dp),
                    )
                    Text(todo.content, style = MoMoType.metadata, color = if (done) palette.muted else palette.ink)
                }
            }
        }
        if (detail != null && detail.attachments.isNotEmpty()) {
            Text(stringResource(R.string.chat_task_deliverables), style = MoMoType.caption, color = palette.muted)
            detail.attachments.forEach { att ->
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(10.dp))
                        .background(palette.surface)
                        .clickable { onPreviewAttachment(att) }
                        .padding(horizontal = 10.dp, vertical = 8.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Icon(Icons.Filled.Description, null, tint = palette.ink, modifier = Modifier.size(16.dp))
                    Text(
                        att.name,
                        style = MoMoType.metadata,
                        color = palette.ink,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f),
                    )
                    Icon(Icons.Filled.ChevronRight, null, tint = palette.muted, modifier = Modifier.size(16.dp))
                }
            }
        }
        if (detail != null && detail.activities.isNotEmpty()) {
            Text(stringResource(R.string.chat_task_activities), style = MoMoType.caption, color = palette.muted)
            detail.activities.takeLast(8).forEach { act ->
                Text("· ${act.title}", style = MoMoType.metadata, color = palette.ink)
            }
        }
        if (detail != null && detail.matchedRules.isNotEmpty()) {
            Text(detail.matchedRules.joinToString(" · "), style = MoMoType.caption, color = palette.muted)
        }
        work.createdAt?.takeIf { it > 0 }?.let { created ->
            Text(
                text = stringResource(R.string.chat_task_started, formatTime(created)),
                style = MoMoType.metadata,
                color = palette.muted,
            )
        }
        val canCancel = (detail?.cancellable ?: work.cancellable) == true &&
            work.cancelRequested != true &&
            work.state in setOf("queued", "running", "finalizing")
        if (canCancel) {
            TextButton(onClick = onCancel) {
                Text(stringResource(R.string.chat_task_cancel), color = palette.failure)
            }
        }
    }
}

@Composable
private fun taskTitle(work: ConversationWork): String {
    val title = work.title?.trim().orEmpty()
    val identifier = work.id.substringAfter(':')
    val internal = title.isEmpty() || title == identifier || title == work.id || title == work.workID
    return if (internal) stringResource(R.string.chat_task_untitled) else title
}

@Composable
private fun taskHintLabel(hint: TaskHint): String = stringResource(
    when (hint) {
        TaskHint.WaitingForComputer -> R.string.task_hint_waiting_computer
        TaskHint.WaitingForConfirmation -> R.string.task_hint_waiting_confirm
        TaskHint.WaitingExternal -> R.string.task_hint_waiting_external
        TaskHint.Queued -> R.string.task_hint_queued
        TaskHint.Finalizing -> R.string.task_hint_finalizing
        TaskHint.NeedsReview -> R.string.task_hint_needs_review
        TaskHint.Running -> R.string.task_hint_running
        TaskHint.Completed -> R.string.task_hint_completed
        TaskHint.Skipped -> R.string.task_hint_skipped
        TaskHint.Stopped -> R.string.task_hint_stopped
        TaskHint.Failed -> R.string.task_hint_failed
    },
)

@Composable
private fun RecordingLinkDialog(
    found: RecordingLinkResult.Found,
    onOpen: () -> Unit,
    onClose: () -> Unit,
) {
    val palette = LocalMoMoPalette.current
    GlassDialog(
        onDismiss = onClose,
        title = stringResource(R.string.link_recording_title),
        confirmLabel = stringResource(R.string.link_open_transcripts),
        dismissLabel = stringResource(R.string.chat_dismiss),
        onConfirm = onOpen,
    ) {
        Column(
            modifier = Modifier
                .heightIn(max = 360.dp)
                .verticalScroll(rememberScrollState()),
            verticalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            val recordedAt = found.span.recordedAt ?: found.source.recordedAt
            recordedAt?.takeIf { it > 0 }?.let {
                Text(formatTime(it), style = MoMoType.metadata, color = palette.muted)
            }
            val speaker = if (found.span.isOwner == true) {
                stringResource(R.string.transcripts_speaker_me)
            } else {
                found.span.speaker?.takeIf { it.isNotBlank() }
            }
            speaker?.let {
                Text(it, style = MoMoType.section, color = palette.ink)
            }
            SelectionContainer {
                Text(found.span.text, style = MoMoType.body, color = palette.ink)
            }
        }
    }
}

@Composable
private fun LinkFailureDialog(
    failure: LinkFailure,
    onOpenTranscripts: () -> Unit,
    onOpenMemory: () -> Unit,
    onClose: () -> Unit,
) {
    val palette = LocalMoMoPalette.current
    GlassDialog(
        onDismiss = onClose,
        title = stringResource(R.string.link_unavailable_title),
        onConfirm = onClose,
    ) {
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(failure.message, style = MoMoType.body, color = palette.muted)
            when (failure.kind) {
                LinkFailureKind.Source -> TextButton(onClick = onOpenTranscripts) {
                    Text(stringResource(R.string.link_open_transcripts), style = MoMoType.menu)
                }
                LinkFailureKind.Memory -> TextButton(onClick = onOpenMemory) {
                    Text(stringResource(R.string.link_open_memory), style = MoMoType.menu)
                }
                LinkFailureKind.Web -> Unit
            }
        }
    }
}

private enum class LinkFailureKind { Source, Memory, Web }

private data class LinkFailure(val message: String, val kind: LinkFailureKind)

private fun formatTime(epochSeconds: Double): String =
    DateFormat.getDateTimeInstance(DateFormat.MEDIUM, DateFormat.SHORT)
        .format(Date((epochSeconds * 1_000).toLong()))

@Composable
private fun PendingControlCards(
    state: ConversationState,
    onRespond: (AgentRun, AgentControl, String) -> Unit,
    onResolveUnknown: (AgentRun) -> Unit,
    onRetryReport: (ConversationWork) -> Unit,
    onOpenDesktop: () -> Unit,
) {
    val palette = LocalMoMoPalette.current
    val controlRuns = state.runs.values
        .filter { !it.isTerminal && !it.pendingControls.isNullOrEmpty() }
        .sortedBy { it.createdAt ?: 0.0 }
    val unknownRuns = state.runs.values
        .filter { it.status == "unknown" && !it.admissionID.isNullOrBlank() && it.executionGeneration != null }
    val retryableWorks = state.works
        .filter { it.reportRetryAvailable == true && it.state != "unknown" && it.reportState != "unknown" }

    val handoffs = computerHandoffs(state.runs.values, state.works)
    if (handoffs.isEmpty() && controlRuns.isEmpty() && unknownRuns.isEmpty() && retryableWorks.isEmpty()) return

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(max = 360.dp)
            .verticalScroll(rememberScrollState())
            .padding(horizontal = 16.dp, vertical = 4.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        handoffs.forEach { handoff ->
            GlassSurface(
                modifier = Modifier.fillMaxWidth(),
                shape = RoundedCornerShape(16.dp),
                contentPadding = PaddingValues(14.dp),
            ) {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Icon(Icons.Filled.Computer, null, modifier = Modifier.size(16.dp), tint = palette.ink)
                        Text(stringResource(R.string.chat_control_computer_title), style = MoMoType.section, color = palette.ink)
                    }
                    handoff.detail?.takeIf { it.isNotBlank() }?.let { detail ->
                        Text(detail, style = MoMoType.metadata, color = palette.muted, maxLines = 2, overflow = TextOverflow.Ellipsis)
                    }
                    Button(onClick = onOpenDesktop) {
                        Text(stringResource(R.string.chat_control_open_desktop))
                    }
                }
            }
        }
        controlRuns.forEach { run ->
            run.pendingControls.orEmpty().forEach { control ->
                val inFlight = "${run.runID}:${control.promptID}" in state.controlsInFlight
                val isComputer = control.kind == "computer"
                var clarifyText by remember(run.runID, control.promptID) { mutableStateOf("") }
                GlassSurface(
                    modifier = Modifier.fillMaxWidth(),
                    shape = RoundedCornerShape(16.dp),
                    contentPadding = PaddingValues(14.dp),
                ) {
                    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            Icon(
                                imageVector = if (isComputer) Icons.Filled.Computer else Icons.Filled.Handyman,
                                contentDescription = null,
                                tint = palette.ink,
                                modifier = Modifier.size(16.dp),
                            )
                            Text(
                                text = stringResource(
                                    when {
                                        isComputer -> R.string.chat_control_computer_title
                                        control.kind == "approval" -> R.string.chat_control_approval_title
                                        else -> R.string.chat_control_clarify_title
                                    },
                                ),
                                style = MoMoType.section,
                                color = palette.ink,
                            )
                        }
                        val detail = control.question?.takeIf { it.isNotBlank() }
                            ?: control.prompt?.takeIf { it.isNotBlank() }
                            ?: control.command?.takeIf { it.isNotBlank() }
                        if (detail != null) {
                            SelectionContainer {
                                Text(detail, style = MoMoType.metadata, color = palette.muted)
                            }
                        }
                        when {
                            isComputer -> {
                                Button(onClick = onOpenDesktop) {
                                    Text(stringResource(R.string.chat_control_open_desktop))
                                }
                            }
                            control.kind == "approval" -> {
                                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                    OutlinedButton(
                                        onClick = { onRespond(run, control, "deny") },
                                        enabled = !inFlight,
                                    ) {
                                        Text(stringResource(R.string.chat_control_deny))
                                    }
                                    val allowChoices = control.choices.orEmpty()
                                    if (allowChoices.isEmpty() || "once" in allowChoices) {
                                        Button(
                                            onClick = { onRespond(run, control, "once") },
                                            enabled = !inFlight,
                                        ) {
                                            Text(stringResource(R.string.chat_control_allow_once))
                                        }
                                    }
                                    if ("always" in allowChoices || "session" in allowChoices) {
                                        val choice = if ("always" in allowChoices) "always" else "session"
                                        OutlinedButton(
                                            onClick = { onRespond(run, control, choice) },
                                            enabled = !inFlight,
                                        ) {
                                            Text(stringResource(R.string.chat_control_allow_always))
                                        }
                                    }
                                }
                            }
                            else -> {
                                Row(
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                                ) {
                                    OutlinedTextField(
                                        value = clarifyText,
                                        onValueChange = { clarifyText = it },
                                        placeholder = { Text(stringResource(R.string.chat_control_clarify_hint)) },
                                        singleLine = true,
                                        modifier = Modifier.weight(1f),
                                    )
                                    Button(
                                        onClick = {
                                            val answer = clarifyText.trim()
                                            if (answer.isNotEmpty()) {
                                                onRespond(run, control, answer)
                                                clarifyText = ""
                                            }
                                        },
                                        enabled = !inFlight && clarifyText.isNotBlank(),
                                    ) {
                                        Text(stringResource(R.string.chat_send))
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        unknownRuns.forEach { run ->
            val inFlight = "resolve:${run.runID}" in state.controlsInFlight
            GlassSurface(
                modifier = Modifier.fillMaxWidth(),
                shape = RoundedCornerShape(16.dp),
                contentPadding = PaddingValues(horizontal = 14.dp, vertical = 10.dp),
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    Text(
                        text = stringResource(R.string.chat_control_unknown_hint),
                        style = MoMoType.caption,
                        color = palette.ink,
                        modifier = Modifier.weight(1f),
                    )
                    TextButton(
                        onClick = { onResolveUnknown(run) },
                        enabled = !inFlight,
                    ) {
                        Text(stringResource(R.string.chat_control_resolve))
                    }
                }
            }
        }
        retryableWorks.forEach { work ->
            val inFlight = "retry:${work.id}" in state.controlsInFlight
            GlassSurface(
                modifier = Modifier.fillMaxWidth(),
                shape = RoundedCornerShape(16.dp),
                contentPadding = PaddingValues(horizontal = 14.dp, vertical = 10.dp),
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    Text(
                        text = work.title?.takeIf { it.isNotBlank() } ?: stringResource(R.string.chat_control_retry_report_hint),
                        style = MoMoType.caption,
                        color = palette.ink,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f),
                    )
                    TextButton(
                        onClick = { onRetryReport(work) },
                        enabled = !inFlight,
                    ) {
                        Text(stringResource(R.string.chat_control_retry_report))
                    }
                }
            }
        }
    }
}

@Composable
private fun ChatBanners(
    state: ConversationState,
    onRefresh: () -> Unit,
    onDismiss: () -> Unit,
    onDismissStall: () -> Unit,
    onSettings: () -> Unit,
) {
    val palette = LocalMoMoPalette.current
    val failure = state.failure
    when {
        failure != null -> Banner(
            text = stringResource(failure),
            color = palette.failure,
            action = stringResource(R.string.chat_retry),
            onAction = onRefresh,
            onDismiss = onDismiss,
        )
        state.connection == ConnectionState.AuthenticationRequired -> Banner(
            text = stringResource(R.string.settings_auth_required),
            color = palette.failure,
            action = stringResource(R.string.chat_retry),
            onAction = onSettings,
        )
        state.connection == ConnectionState.Retrying || state.connection == ConnectionState.Unavailable -> Banner(
            text = stringResource(
                if (state.connection == ConnectionState.Retrying) R.string.chat_reconnecting
                else R.string.chat_connection_lost,
            ),
            color = palette.muted,
            action = stringResource(R.string.chat_retry),
            onAction = onRefresh,
        )
        (state.lastStall?.durationMs ?: 0) >= 2_500 -> Banner(
            text = stringResource(R.string.chat_host_stall_notice, state.lastStall!!.durationMs),
            color = palette.muted,
            action = stringResource(R.string.chat_dismiss),
            onAction = onDismissStall,
        )
    }
}

@Composable
private fun Banner(
    text: String,
    color: Color,
    action: String,
    onAction: () -> Unit,
    onDismiss: (() -> Unit)? = null,
) {
    val palette = LocalMoMoPalette.current
    GlassSurface(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 16.dp, vertical = 4.dp),
        shape = RoundedCornerShape(16.dp),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(start = 14.dp, end = 4.dp, top = 2.dp, bottom = 2.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(text, style = MoMoType.caption, color = color, modifier = Modifier.weight(1f))
            TextButton(onClick = onAction) { Text(action, style = MoMoType.caption, color = palette.ink) }
            if (onDismiss != null) {
                TextButton(onClick = onDismiss) {
                    Text(stringResource(R.string.chat_dismiss), style = MoMoType.caption, color = palette.ink)
                }
            }
        }
    }
}

private fun findAttachment(state: ConversationState, id: String): AgentAttachment? {
    if (id.isEmpty()) return null
    state.messages.asSequence().flatMap { it.attachments.orEmpty().asSequence() }
        .firstOrNull { it.id == id }?.let { return it }
    state.outgoing.asSequence().flatMap { it.attachments.asSequence() }
        .firstOrNull { it.id == id }?.let { return it }
    state.workDetail?.attachments.orEmpty()
        .firstOrNull { it.id == id }?.let { return it }
    return state.attachments.firstOrNull { it.id == id }
}

private fun copyText(context: Context, value: String) {
    val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
    clipboard.setPrimaryClip(ClipData.newPlainText("MoMo", value))
}

internal fun readBoundedBytes(stream: InputStream, maxBytes: Int): ByteArray {
    val output = ByteArrayOutputStream()
    val buffer = ByteArray(64 * 1024)
    var total = 0
    while (true) {
        val read = stream.read(buffer)
        if (read <= 0) break
        total += read
        if (total > maxBytes) throw IllegalArgumentException("attachment too large")
        output.write(buffer, 0, read)
    }
    return output.toByteArray()
}

private fun declaredSize(context: Context, uri: Uri): Long? = runCatching {
    context.contentResolver.query(uri, arrayOf(OpenableColumns.SIZE), null, null, null)?.use { cursor ->
        if (cursor.moveToFirst() && !cursor.isNull(0)) cursor.getLong(0) else null
    }
}.getOrNull()

private fun imageAttachment(context: Context, uri: Uri): AgentAttachment {
    val resolver = context.contentResolver
    val name = displayName(context, uri, "image.jpg")
    val ext = name.substringAfterLast('.', "").lowercase()
    val rawMime = resolver.getType(uri)?.lowercase().orEmpty()
    val mime = when {
        rawMime in AgentAttachment.SUPPORTED_IMAGE_MEDIA_TYPES -> rawMime
        rawMime == "image/jpg" -> "image/jpeg"
        ext in setOf("jpg", "jpeg") -> "image/jpeg"
        ext == "png" -> "image/png"
        ext == "webp" -> "image/webp"
        ext == "heic" -> "image/heic"
        ext == "heif" -> "image/heif"
        ext == "gif" -> "image/gif"
        else -> throw IllegalArgumentException("unsupported image")
    }
    val knownSize = declaredSize(context, uri)
    if (knownSize != null && knownSize > AgentAttachment.MAX_ATTACHMENT_BYTES) {
        throw IllegalArgumentException("image too large")
    }
    val bytes = resolver.openInputStream(uri)?.use { stream ->
        readBoundedBytes(stream, AgentAttachment.MAX_ATTACHMENT_BYTES)
    } ?: throw IllegalArgumentException("cannot read image")
    if (bytes.isEmpty()) throw IllegalArgumentException("image too large")
    val bitmap = decodeThumbnailBitmap(context, uri, bytes, maxSide = 512)
        ?: throw IllegalArgumentException("cannot decode image")
    val preview = previewJpeg(bitmap) ?: throw IllegalArgumentException("cannot preview image")
    return AgentAttachment(
        id = UUID.randomUUID().toString().lowercase(),
        name = name,
        kind = "image",
        mediaType = mime,
        byteCount = bytes.size,
        data = Base64.encodeToString(bytes, Base64.NO_WRAP),
        preview = Base64.encodeToString(preview, Base64.NO_WRAP),
    )
}

internal fun decodeBoundedBitmap(bytes: ByteArray, maxSide: Int): Bitmap? {
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
    val longest = maxOf(bounds.outWidth, bounds.outHeight)
    if (longest <= 0) return null
    var sample = 1
    while (longest / (sample * 2) >= maxSide) {
        sample *= 2
    }
    val opts = BitmapFactory.Options().apply { inSampleSize = sample }
    return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts)
}

private fun decodeThumbnailBitmap(context: Context, uri: Uri, bytes: ByteArray, maxSide: Int): Bitmap? {
    decodeBoundedBitmap(bytes, maxSide)?.let { return it }
    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
        return runCatching {
            val source = ImageDecoder.createSource(context.contentResolver, uri)
            ImageDecoder.decodeBitmap(source) { decoder, info, _ ->
                decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
                val w = info.size.width
                val h = info.size.height
                val longest = maxOf(w, h)
                if (longest > maxSide && longest > 0) {
                    val scale = maxSide.toFloat() / longest.toFloat()
                    decoder.setTargetSize(
                        (w * scale).toInt().coerceAtLeast(1),
                        (h * scale).toInt().coerceAtLeast(1),
                    )
                }
            }
        }.getOrNull()
    }
    return null
}

private val SUPPORTED_TEXT_EXTENSIONS = setOf(
    "txt", "md", "markdown", "html", "htm", "json", "csv", "tsv", "xml", "yaml", "yml",
    "toml", "ini", "cfg", "conf", "log", "kt", "kts", "java", "swift", "py", "js", "jsx",
    "ts", "tsx", "c", "h", "cpp", "hpp", "cc", "go", "rs", "rb", "php", "sh", "bash", "zsh",
    "sql", "css", "scss", "gradle", "properties", "env",
)

private fun documentAttachment(context: Context, uri: Uri): AgentAttachment {
    val resolver = context.contentResolver
    val name = displayName(context, uri, "document")
    val mime = resolver.getType(uri).orEmpty().lowercase()
    val extension = name.substringAfterLast('.', "").lowercase()
    if (mime.startsWith("image/") || extension in setOf("jpg", "jpeg", "png", "webp", "heic", "heif", "gif")) {
        return imageAttachment(context, uri)
    }
    val supportedMime = mime.startsWith("text/") ||
        mime == "application/json" ||
        mime == "application/xml" ||
        mime == "application/javascript" ||
        mime == "application/x-yaml" ||
        mime == "text/csv"
    if (!supportedMime && extension !in SUPPORTED_TEXT_EXTENSIONS) {
        throw IllegalArgumentException("unsupported document")
    }
    val knownSize = declaredSize(context, uri)
    if (knownSize != null && knownSize > 256_000L) throw IllegalArgumentException("document too large")
    val rawBytes = resolver.openInputStream(uri)?.use { stream ->
        readBoundedBytes(stream, 256_000)
    } ?: throw IllegalArgumentException("cannot read document")
    val text = rawBytes.toString(Charsets.UTF_8)
    if (text.isBlank() || text.indexOf('\u0000') >= 0) throw IllegalArgumentException("unsupported document")
    val resolvedMime = when {
        extension in setOf("html", "htm") || mime.contains("html") -> "text/html"
        extension in setOf("md", "markdown") || mime.contains("markdown") -> "text/markdown"
        mime.isNotBlank() -> mime
        else -> "text/plain"
    }
    return AgentAttachment(
        id = UUID.randomUUID().toString().lowercase(),
        name = name,
        kind = "document",
        mediaType = resolvedMime,
        byteCount = rawBytes.size,
        text = text,
    )
}

private fun displayName(context: Context, uri: Uri, fallback: String): String {
    val name = runCatching {
        context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) cursor.getString(0) else null
        }
    }.getOrNull() ?: fallback
    return name.replace("\n", " ").replace("\u0000", "").take(256).ifBlank { fallback }
}

private fun previewJpeg(source: Bitmap): ByteArray? {
    var bitmap = source
    val maxSide = 160
    val scale = minOf(1f, maxSide.toFloat() / maxOf(source.width, source.height))
    if (scale < 1f) {
        bitmap = source.scale(
            (source.width * scale).toInt().coerceAtLeast(1),
            (source.height * scale).toInt().coerceAtLeast(1),
        )
    }
    for (quality in intArrayOf(72, 60, 48, 36, 28)) {
        val output = ByteArrayOutputStream()
        bitmap.compress(Bitmap.CompressFormat.JPEG, quality, output)
        if (output.size() <= 64_000) return output.toByteArray()
    }
    return null
}
