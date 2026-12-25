package com.momoagent.android.ui

import android.content.Context
import android.graphics.Bitmap
import android.graphics.SurfaceTexture
import android.view.TextureView
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculatePan
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.displayCutout
import androidx.compose.foundation.layout.systemBars
import androidx.compose.foundation.layout.union
import androidx.compose.foundation.layout.windowInsetsPadding
import com.momoagent.android.remote.desktopShortcut
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.outlined.DesktopMac
import androidx.compose.material.icons.outlined.Keyboard
import androidx.compose.material.icons.outlined.KeyboardHide
import androidx.compose.material.icons.outlined.Mouse
import androidx.compose.material.icons.outlined.SwapVert
import androidx.compose.material.icons.outlined.TouchApp
import androidx.compose.material.icons.outlined.ZoomOutMap
import androidx.compose.material3.AssistChip
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.momoagent.android.R
import com.momoagent.android.data.DesktopInputEvent
import com.momoagent.android.data.DesktopStatus
import com.momoagent.android.remote.ConversationStore
import com.momoagent.android.remote.DesktopFailure
import com.momoagent.android.remote.DesktopState
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlin.math.abs
import kotlin.math.min
import org.webrtc.EglBase
import org.webrtc.EglRenderer
import org.webrtc.GlRectDrawer
import org.webrtc.VideoFrame
import org.webrtc.VideoSink
import com.momoagent.android.remote.DesktopVideoFeed

private enum class DesktopPointerMode { Direct, Trackpad, Scroll }

@Composable
fun DesktopScreen(store: ConversationStore, onClose: () -> Unit) {
    val context = LocalContext.current
    val session = remember(store, context) { store.newDesktopSession(context.applicationContext) }
    val state by session.state.collectAsStateWithLifecycle()
    var pointerMode by rememberSaveable(state.controlling) { mutableStateOf(DesktopPointerMode.Direct) }
    var showKeyboard by rememberSaveable(state.controlling) { mutableStateOf(false) }
    var keyboardText by rememberSaveable { mutableStateOf("") }
    var activeModifiers by remember { mutableStateOf(setOf<String>()) }
    var lastPoint by remember { mutableStateOf(Offset(0.5f, 0.5f)) }
    var zoomScale by remember { mutableFloatStateOf(1f) }
    var panOffset by remember(showKeyboard) { mutableStateOf(Offset.Zero) }

    val lifecycleOwner = LocalLifecycleOwner.current
    DisposableEffect(lifecycleOwner, session) {
        val observer = LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_STOP -> session.pause()
                Lifecycle.Event.ON_START -> session.open()
                else -> Unit
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        session.open()
        onDispose {
            lifecycleOwner.lifecycle.removeObserver(observer)
            session.close()
        }
    }

    fun emitKey(keyName: String, extraModifiers: List<String> = emptyList()) {
        val combined = (activeModifiers + extraModifiers).sorted()
        session.send(
            DesktopInputEvent(
                kind = "key",
                key = keyName,
                modifiers = combined.takeIf { it.isNotEmpty() },
            ),
        )
        activeModifiers = emptySet()
    }

    fun sendKeyboardText() {
        val value = keyboardText
        if (value.isEmpty()) return
        val shortcut = desktopShortcut(value, activeModifiers)
        if (shortcut != null) session.send(shortcut) else session.sendText(value)
        activeModifiers = emptySet()
        keyboardText = ""
    }

    Dialog(
        onDismissRequest = onClose,
        properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false),
    ) {
        androidx.activity.compose.BackHandler(enabled = showKeyboard) {
            activeModifiers = emptySet()
            showKeyboard = false
        }
        val palette = LocalMoMoPalette.current
        Box(Modifier.fillMaxSize().background(palette.canvas)
            .windowInsetsPadding(WindowInsets.systemBars.union(WindowInsets.displayCutout))) {
        Column(Modifier.fillMaxSize()) {
            Row(
                Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(
                    stringResource(R.string.chat_desktop),
                    style = MoMoType.title,
                    color = palette.ink,
                    modifier = Modifier.weight(1f),
                )
                state.telemetry?.compactBadge?.takeIf { it.isNotBlank() }?.let { badge ->
                    Surface(
                        color = palette.surface,
                        shape = RoundedCornerShape(999.dp),
                    ) {
                        Text(
                            text = badge,
                            style = MoMoType.caption,
                            color = palette.muted,
                            modifier = Modifier.padding(horizontal = 10.dp, vertical = 4.dp),
                        )
                    }
                }
                GlassIconButton(Icons.Filled.Close, stringResource(R.string.desktop_close), onClose)
            }
            val status = state.status
            val failure = state.failure
            val issue = when {
                failure != null -> failureText(failure)
                status != null && !state.permitted -> permissionText(status)
                else -> null
            }
            if (!state.hasLivePicture || status?.approved == false || status?.screen == false || failure == DesktopFailure.Revoked) {
                DesktopPlaceholder(
                    issue,
                    onRetry = session::retry,
                    onRelease = if (state.controlling && !state.claiming) session::release else null,
                )
            } else {
                val frameW = state.videoWidth.takeIf { it > 0 } ?: state.picture?.width ?: 16
                val frameH = state.videoHeight.takeIf { it > 0 } ?: state.picture?.height ?: 9
                BoxWithConstraints(Modifier.weight(1f).fillMaxWidth().padding(horizontal = 12.dp, vertical = 8.dp)) {
                    val wide = maxWidth >= 560.dp && maxWidth > maxHeight
                    val preview: @Composable (Modifier) -> Unit = { modifier ->
                        DesktopViewer(
                            picture = state.picture,
                            videoTrack = state.videoTrack,
                            eglBaseContext = state.eglBaseContext,
                            frameWidth = frameW,
                            frameHeight = frameH,
                            controlling = state.controlling && state.permitted && issue == null,
                            pointerMode = pointerMode,
                            keyboardOpen = showKeyboard,
                            cursorPoint = lastPoint,
                            zoomScale = zoomScale,
                            panOffset = panOffset,
                            onTransformChange = { nextZoom, nextPan ->
                                zoomScale = nextZoom
                                panOffset = nextPan
                            },
                            onPoint = { lastPoint = it },
                            onInput = session::send,
                            modifier = modifier
                                .aspectRatio(frameW.toFloat() / frameH.toFloat())
                                .clip(RoundedCornerShape(8.dp)),
                        )
                    }
                    val tools: @Composable () -> Unit = {
                        DesktopControls(
                            state = state,
                            issue = issue,
                            onRetry = session::retry,
                            pointerMode = pointerMode,
                            onSelectPointerMode = { pointerMode = it },
                            isZoomed = zoomScale > 1.05f,
                            onResetZoom = {
                                zoomScale = 1f
                                panOffset = Offset.Zero
                            },
                            onRightClick = {
                                session.send(
                                    DesktopInputEvent(
                                        kind = "right_click",
                                        x = lastPoint.x.toDouble(),
                                        y = lastPoint.y.toDouble(),
                                    ),
                                )
                            },
                            keyboardOpen = showKeyboard,
                            onToggleKeyboard = { showKeyboard = !showKeyboard },
                            onControl = { if (state.controlling) session.release() else session.claim() },
                        )
                    }
                    if (wide) {
                        Row(
                            Modifier.fillMaxSize(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(16.dp),
                        ) {
                            Box(Modifier.weight(1f), contentAlignment = Alignment.Center) { preview(Modifier) }
                            Column(Modifier.width(184.dp).verticalScroll(rememberScrollState())) { tools() }
                        }
                    } else {
                        Column(
                            Modifier.fillMaxSize(),
                            verticalArrangement = Arrangement.Center,
                            horizontalAlignment = Alignment.CenterHorizontally,
                        ) {
                            preview(Modifier.weight(1f, fill = false))
                            Spacer(Modifier.height(12.dp))
                            tools()
                        }
                    }
                }
            }
        }
        if (showKeyboard && state.controlling && state.permitted && state.hasLivePicture && state.failure == null) {
            Box(Modifier.align(Alignment.BottomCenter).imePadding()) {
                    DockedDesktopKeyboardBar(
                        keyboardText = keyboardText,
                        onTextChange = { keyboardText = it },
                        activeModifiers = activeModifiers,
                        onToggleModifier = { mod ->
                            activeModifiers = if (mod in activeModifiers) activeModifiers - mod else activeModifiers + mod
                        },
                        onEmitKey = ::emitKey,
                        onSendText = ::sendKeyboardText,
                        onClose = {
                            activeModifiers = emptySet()
                            showKeyboard = false
                        },
                    )
                }
            }
        }
    }
}

@Composable
private fun DockedDesktopKeyboardBar(
    keyboardText: String,
    onTextChange: (String) -> Unit,
    activeModifiers: Set<String>,
    onToggleModifier: (String) -> Unit,
    onEmitKey: (String, List<String>) -> Unit,
    onSendText: () -> Unit,
    onClose: () -> Unit,
) {
    val palette = LocalMoMoPalette.current
    Surface(
        color = palette.surface,
        tonalElevation = 2.dp,
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 10.dp, vertical = 6.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            HorizontalDivider(color = palette.line)
            Row(
                modifier = Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()),
                horizontalArrangement = Arrangement.spacedBy(6.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                listOf(
                    "command" to "⌘",
                    "control" to "⌃",
                    "option" to "⌥",
                    "shift" to "⇧",
                ).forEach { (mod, label) ->
                    FilterChip(
                        selected = mod in activeModifiers,
                        onClick = { onToggleModifier(mod) },
                        label = { Text(label, style = MoMoType.caption) },
                    )
                }
                listOf(
                    "escape" to "Esc",
                    "tab" to "Tab",
                    "return" to "↵",
                    "backspace" to "⌫",
                    "left" to "←",
                    "down" to "↓",
                    "up" to "↑",
                    "right" to "→",
                ).forEach { (keyName, label) ->
                    AssistChip(
                        onClick = { onEmitKey(keyName, emptyList()) },
                        label = { Text(label, style = MoMoType.caption) },
                    )
                }
                listOf(
                    Triple("c", listOf("command"), "⌘C"),
                    Triple("v", listOf("command"), "⌘V"),
                    Triple("z", listOf("command"), "⌘Z"),
                    Triple("space", listOf("command"), "⌘Space"),
                ).forEach { (keyName, mods, label) ->
                    AssistChip(
                        onClick = { onEmitKey(keyName, mods) },
                        label = { Text(label, style = MoMoType.caption) },
                    )
                }
            }
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                OutlinedTextField(
                    value = keyboardText,
                    onValueChange = onTextChange,
                    placeholder = { Text(stringResource(R.string.desktop_keyboard_hint), style = MoMoType.caption) },
                    singleLine = false,
                    maxLines = 2,
                    keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send),
                    keyboardActions = KeyboardActions(onSend = { onSendText() }),
                    modifier = Modifier.weight(1f),
                )
                IconButton(
                    onClick = onSendText,
                    enabled = keyboardText.isNotEmpty(),
                ) {
                    Icon(
                        Icons.AutoMirrored.Filled.Send,
                        contentDescription = stringResource(R.string.chat_send),
                        tint = if (keyboardText.isNotEmpty()) palette.ink else palette.muted,
                    )
                }
                IconButton(onClick = onClose) {
                    Icon(
                        Icons.Outlined.KeyboardHide,
                        contentDescription = stringResource(R.string.desktop_keyboard_close),
                        tint = palette.muted,
                    )
                }
            }
        }
    }
}

@Composable
private fun DesktopPlaceholder(issue: String?, onRetry: () -> Unit, onRelease: (() -> Unit)?) {
    val palette = LocalMoMoPalette.current
    Column(
        Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(24.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center,
    ) {
        Icon(Icons.Outlined.DesktopMac, null, tint = palette.muted, modifier = Modifier.size(48.dp))
        Spacer(Modifier.height(18.dp))
        Text(
            issue ?: stringResource(R.string.desktop_connecting),
            style = MoMoType.body,
            color = palette.ink,
            textAlign = TextAlign.Center,
            modifier = Modifier.widthIn(max = 340.dp),
        )
        Spacer(Modifier.height(14.dp))
        if (issue == null) CircularProgressIndicator(Modifier.size(20.dp), color = palette.muted, strokeWidth = 2.dp)
        else Button(onClick = onRetry) { Text(stringResource(R.string.desktop_retry)) }
        if (onRelease != null) TextButton(onClick = onRelease) { Text(stringResource(R.string.desktop_release_control)) }
    }
}

@Composable
private fun DesktopControls(
    state: DesktopState,
    issue: String?,
    onRetry: () -> Unit,
    pointerMode: DesktopPointerMode,
    onSelectPointerMode: (DesktopPointerMode) -> Unit,
    isZoomed: Boolean,
    onResetZoom: () -> Unit,
    onRightClick: () -> Unit,
    keyboardOpen: Boolean,
    onToggleKeyboard: () -> Unit,
    onControl: () -> Unit,
) {
    val palette = LocalMoMoPalette.current
    Column(
        horizontalAlignment = Alignment.CenterHorizontally,
        modifier = Modifier.fillMaxWidth(),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Text(
            issue ?: stringResource(
                when {
                    state.otherDevice -> R.string.desktop_owner_other
                    state.controlling -> R.string.desktop_controlling
                    else -> R.string.desktop_view_only
                },
            ),
            style = MoMoType.metadata,
            color = palette.muted,
            textAlign = TextAlign.Center,
        )
        if (issue != null) {
            TextButton(onClick = onRetry) { Text(stringResource(R.string.desktop_retry)) }
        }
        if (state.controlling && issue == null) {
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally)) {
                FilterChip(
                    selected = pointerMode == DesktopPointerMode.Trackpad,
                    onClick = {
                        onSelectPointerMode(
                            if (pointerMode == DesktopPointerMode.Trackpad) DesktopPointerMode.Direct
                            else DesktopPointerMode.Trackpad,
                        )
                    },
                    label = { Text(stringResource(R.string.desktop_trackpad_mode)) },
                    leadingIcon = { Icon(Icons.Outlined.TouchApp, null, modifier = Modifier.size(18.dp)) },
                )
                FilterChip(
                    selected = pointerMode == DesktopPointerMode.Scroll,
                    onClick = {
                        onSelectPointerMode(
                            if (pointerMode == DesktopPointerMode.Scroll) DesktopPointerMode.Direct
                            else DesktopPointerMode.Scroll,
                        )
                    },
                    label = { Text(stringResource(R.string.desktop_scroll_mode)) },
                    leadingIcon = { Icon(Icons.Outlined.SwapVert, null, modifier = Modifier.size(18.dp)) },
                )
                AssistChip(
                    onClick = onRightClick,
                    label = { Text(stringResource(R.string.desktop_right_click)) },
                    leadingIcon = { Icon(Icons.Outlined.Mouse, null, modifier = Modifier.size(18.dp)) },
                )
                FilterChip(
                    selected = keyboardOpen,
                    onClick = onToggleKeyboard,
                    label = { Text(stringResource(R.string.desktop_keyboard)) },
                    leadingIcon = { Icon(Icons.Outlined.Keyboard, null, modifier = Modifier.size(18.dp)) },
                )
                if (isZoomed) {
                    AssistChip(
                        onClick = onResetZoom,
                        label = { Text("1×") },
                        leadingIcon = { Icon(Icons.Outlined.ZoomOutMap, null, modifier = Modifier.size(16.dp)) },
                    )
                }
            }
            Text(
                stringResource(
                    when (pointerMode) {
                        DesktopPointerMode.Scroll -> R.string.desktop_scroll_hint
                        DesktopPointerMode.Trackpad -> R.string.desktop_trackpad_hint
                        DesktopPointerMode.Direct -> R.string.desktop_hint
                    },
                ),
                style = MoMoType.caption,
                color = palette.muted,
                textAlign = TextAlign.Center,
            )
        } else if (isZoomed) {
            AssistChip(
                onClick = onResetZoom,
                label = { Text("1×") },
                leadingIcon = { Icon(Icons.Outlined.ZoomOutMap, null, modifier = Modifier.size(16.dp)) },
            )
        }
        Button(
            onClick = onControl,
            enabled = (state.controlling && !state.claiming) || state.canClaim,
        ) {
            Text(
                stringResource(
                    when {
                        state.claiming -> R.string.desktop_claiming
                        state.controlling -> R.string.desktop_release_control
                        else -> R.string.desktop_take_control
                    },
                ),
            )
        }
    }
}

@Composable
private fun DesktopViewer(
    picture: Bitmap?,
    videoTrack: DesktopVideoFeed?,
    eglBaseContext: EglBase.Context?,
    frameWidth: Int,
    frameHeight: Int,
    controlling: Boolean,
    pointerMode: DesktopPointerMode,
    keyboardOpen: Boolean,
    cursorPoint: Offset,
    zoomScale: Float,
    panOffset: Offset,
    onTransformChange: (Float, Offset) -> Unit,
    onPoint: (Offset) -> Unit,
    onInput: (DesktopInputEvent) -> Unit,
    modifier: Modifier = Modifier,
) {
    var container by remember { mutableStateOf(IntSize.Zero) }
    var lastTapAt by remember { mutableLongStateOf(0L) }
    var lastTapPoint by remember { mutableStateOf(Offset.Zero) }
    val tapSlop = with(LocalDensity.current) { 36.dp.toPx() }
    val haptic = LocalHapticFeedback.current
    val imageRect = remember(frameWidth, frameHeight, container) {
        fittedRect(frameWidth, frameHeight, container)
    }

    // Keep live state references so pointerInput(Unit) NEVER cancels mid-gesture on zoom/pan updates.
    val latestKeyboardOpen by rememberUpdatedState(keyboardOpen)
    val latestControlling by rememberUpdatedState(controlling)
    val latestPointerMode by rememberUpdatedState(pointerMode)
    val latestCursorPoint by rememberUpdatedState(cursorPoint)
    val latestZoomScale by rememberUpdatedState(zoomScale)
    val latestPanOffset by rememberUpdatedState(panOffset)
    val latestImageRect by rememberUpdatedState(imageRect)
    val latestContainer by rememberUpdatedState(container)
    val latestFrameWidth by rememberUpdatedState(frameWidth)
    val latestOnTransformChange by rememberUpdatedState(onTransformChange)
    val latestOnPoint by rememberUpdatedState(onPoint)
    val latestOnInput by rememberUpdatedState(onInput)

    fun mapToNormalized(screenPoint: Offset, scale: Float, pan: Offset): Offset? {
        val c = latestContainer
        val rect = latestImageRect
        if (c.width <= 0 || c.height <= 0 || rect == Rect.Zero) return null
        val cx = c.width / 2f
        val cy = c.height / 2f
        val unzoomed = Offset(
            x = (screenPoint.x - cx - pan.x) / scale + cx,
            y = (screenPoint.y - cy - pan.y) / scale + cy,
        )
        return normalize(unzoomed, rect)
    }

    Box(modifier = modifier.onSizeChanged { container = it }) {
        Box(
            modifier = Modifier
                .fillMaxSize()
                .graphicsLayer(
                    scaleX = zoomScale,
                    scaleY = zoomScale,
                    translationX = panOffset.x,
                    translationY = panOffset.y,
                ),
        ) {
            if (videoTrack != null && eglBaseContext != null) {
                WebRtcVideoSurface(
                    videoTrack = videoTrack,
                    eglBaseContext = eglBaseContext,
                    modifier = Modifier.fillMaxSize(),
                )
            } else if (picture != null) {
                Image(
                    bitmap = picture.asImageBitmap(),
                    contentDescription = stringResource(R.string.chat_desktop),
                    contentScale = ContentScale.Fit,
                    modifier = Modifier.fillMaxSize(),
                )
            }
            if (controlling && pointerMode == DesktopPointerMode.Trackpad && imageRect != Rect.Zero) {
                Canvas(Modifier.fillMaxSize()) {
                    val cx = imageRect.left + cursorPoint.x * imageRect.width
                    val cy = imageRect.top + cursorPoint.y * imageRect.height
                    val radius = (7.dp.toPx() / zoomScale.coerceAtLeast(1f))
                    drawCircle(
                        color = Color.Black.copy(alpha = 0.72f),
                        radius = radius,
                        center = Offset(cx, cy),
                    )
                    drawCircle(
                        color = Color.White,
                        radius = radius,
                        center = Offset(cx, cy),
                        style = Stroke(width = 2.dp.toPx() / zoomScale.coerceAtLeast(1f)),
                    )
                }
            }
        }
        Box(
            modifier = Modifier
                .fillMaxSize()
                .pointerInput(Unit) {
                    awaitEachGesture {
                        val down = awaitFirstDown(requireUnconsumed = false)
                        val downTimeMs = System.currentTimeMillis()
                        val start = down.position
                        var last = start
                        var moved = Offset.Zero
                        var dragging = false
                        var panningZoomed = false
                        var trackpadDragging = false
                        var longPressRightClicked = false
                        var multiTouchUsed = false
                        var multiTouchStartMs = 0L
                        var multiTouchTotalZoomDelta = 0f
                        var multiTouchTotalPan = 0f
                        var curScale = latestZoomScale
                        var curPan = latestPanOffset
                        var virtualCursor = latestCursorPoint

                        while (true) {
                            val event = awaitPointerEvent()
                            val activePointers = event.changes.count { it.pressed }
                            val isControlling = latestControlling
                            val mode = latestPointerMode
                            val rect = latestImageRect

                            if (activePointers >= 2 || (multiTouchUsed && activePointers > 0)) {
                                if (!multiTouchUsed) {
                                    multiTouchStartMs = System.currentTimeMillis()
                                    if (dragging && mode == DesktopPointerMode.Direct && isControlling) {
                                        (mapToNormalized(last, curScale, curPan) ?: latestCursorPoint).let {
                                            latestOnInput(DesktopInputEvent(kind = "mouse_up", x = it.x.toDouble(), y = it.y.toDouble()))
                                        }
                                        dragging = false
                                    } else if (trackpadDragging && isControlling) {
                                        latestOnInput(
                                            DesktopInputEvent(
                                                kind = "mouse_up",
                                                x = virtualCursor.x.toDouble(),
                                                y = virtualCursor.y.toDouble(),
                                            ),
                                        )
                                        trackpadDragging = false
                                    }
                                }
                                multiTouchUsed = true
                                val zoomChange = event.calculateZoom()
                                val panChange = event.calculatePan()
                                multiTouchTotalZoomDelta += abs(zoomChange - 1f)
                                multiTouchTotalPan += panChange.getDistance()

                                // Trackpad 2-finger vertical/horizontal drag scrolls Mac when not pinching.
                                if (isControlling && mode == DesktopPointerMode.Trackpad &&
                                    multiTouchTotalZoomDelta < 0.08f && multiTouchTotalPan > viewConfiguration.touchSlop
                                ) {
                                    if (rect != Rect.Zero) {
                                        val pixelScale = latestFrameWidth / (rect.width * curScale)
                                        val dx = (panChange.x * pixelScale).toInt().coerceIn(-1_000, 1_000)
                                        val dy = (panChange.y * pixelScale).toInt().coerceIn(-1_000, 1_000)
                                        if (dx != 0 || dy != 0) {
                                            latestOnInput(
                                                DesktopInputEvent(
                                                    kind = "scroll",
                                                    x = virtualCursor.x.toDouble(),
                                                    y = virtualCursor.y.toDouble(),
                                                    delta = dy,
                                                    deltaX = dx,
                                                ),
                                            )
                                        }
                                    }
                                } else {
                                    val nextScale = (curScale * zoomChange).coerceIn(1f, 6f)
                                    val nextPan = if (nextScale <= 1.02f) {
                                        Offset.Zero
                                    } else {
                                        val maxX = size.width * (nextScale - 1f) / 2f
                                        val maxY = size.height * (nextScale - 1f) / 2f
                                        Offset(
                                            (curPan.x + panChange.x).coerceIn(-maxX, maxX),
                                            (curPan.y + panChange.y).coerceIn(-maxY, maxY),
                                        )
                                    }
                                    curScale = nextScale
                                    curPan = nextPan
                                    latestOnTransformChange(nextScale, nextPan)
                                }
                                event.changes.forEach { it.consume() }
                                continue
                            }

                            if (multiTouchUsed) {
                                // Two-finger quick tap triggers right click.
                                val elapsed = System.currentTimeMillis() - multiTouchStartMs
                                if (isControlling && elapsed < 260L &&
                                    multiTouchTotalZoomDelta < 0.06f &&
                                    multiTouchTotalPan < viewConfiguration.touchSlop
                                ) {
                                    val target = if (mode == DesktopPointerMode.Trackpad) {
                                        virtualCursor
                                    } else {
                                        mapToNormalized(start, curScale, curPan)
                                    }
                                    target?.let {
                                        haptic.performHapticFeedback(HapticFeedbackType.LongPress)
                                        latestOnInput(
                                            DesktopInputEvent(kind = "right_click", x = it.x.toDouble(), y = it.y.toDouble()),
                                        )
                                        latestOnPoint(it)
                                    }
                                }
                                break
                            }

                            val change = event.changes.firstOrNull { it.id == down.id } ?: break

                            if (!isControlling) {
                                if (!change.pressed) break
                                if (curScale > 1.02f) {
                                    val panDelta = change.position - last
                                    last = change.position
                                    val maxX = size.width * (curScale - 1f) / 2f
                                    val maxY = size.height * (curScale - 1f) / 2f
                                    curPan = Offset(
                                        (curPan.x + panDelta.x).coerceIn(-maxX, maxX),
                                        (curPan.y + panDelta.y).coerceIn(-maxY, maxY),
                                    )
                                    latestOnTransformChange(curScale, curPan)
                                    change.consume()
                                }
                                continue
                            }

                            if (!change.pressed) {
                                val holdDuration = System.currentTimeMillis() - downTimeMs
                                if (longPressRightClicked || panningZoomed) {
                                    break
                                } else if (trackpadDragging) {
                                    latestOnInput(
                                        DesktopInputEvent(
                                            kind = "mouse_up",
                                            x = virtualCursor.x.toDouble(),
                                            y = virtualCursor.y.toDouble(),
                                        ),
                                    )
                                } else if (dragging) {
                                    if (mode == DesktopPointerMode.Direct) {
                                        (mapToNormalized(last, curScale, curPan) ?: latestCursorPoint).let {
                                            latestOnInput(DesktopInputEvent(kind = "mouse_up", x = it.x.toDouble(), y = it.y.toDouble()))
                                        }
                                    }
                                } else if (holdDuration >= 450L) {
                                    val target = if (mode == DesktopPointerMode.Trackpad) {
                                        virtualCursor
                                    } else {
                                        mapToNormalized(start, curScale, curPan)
                                    }
                                    target?.let {
                                        haptic.performHapticFeedback(HapticFeedbackType.LongPress)
                                        latestOnInput(DesktopInputEvent(kind = "right_click", x = it.x.toDouble(), y = it.y.toDouble()))
                                        latestOnPoint(it)
                                    }
                                } else {
                                    val now = System.currentTimeMillis()
                                    val isDouble = now - lastTapAt < 320L &&
                                        (start - lastTapPoint).getDistance() < tapSlop
                                    val target = if (mode == DesktopPointerMode.Trackpad) {
                                        virtualCursor
                                    } else {
                                        mapToNormalized(start, curScale, curPan)
                                    }
                                    target?.let {
                                        latestOnInput(
                                            DesktopInputEvent(
                                                kind = if (isDouble) "double_click" else "click",
                                                x = it.x.toDouble(),
                                                y = it.y.toDouble(),
                                                clickCount = if (isDouble) 2 else 1,
                                            ),
                                        )
                                        latestOnPoint(it)
                                    }
                                    lastTapAt = now
                                    lastTapPoint = start
                                }
                                break
                            }

                            val delta = change.position - last
                            last = change.position
                            moved += delta

                            // Long press + hold stationary in Direct mode fires immediate haptic right-click feedback.
                            val heldMs = System.currentTimeMillis() - downTimeMs
                            if (!dragging && !panningZoomed && !trackpadDragging && !longPressRightClicked &&
                                mode == DesktopPointerMode.Direct && heldMs >= 480L &&
                                moved.getDistance() <= viewConfiguration.touchSlop
                            ) {
                                mapToNormalized(start, curScale, curPan)?.let {
                                    longPressRightClicked = true
                                    haptic.performHapticFeedback(HapticFeedbackType.LongPress)
                                    latestOnInput(DesktopInputEvent(kind = "right_click", x = it.x.toDouble(), y = it.y.toDouble()))
                                    latestOnPoint(it)
                                }
                                continue
                            }

                            if (longPressRightClicked) continue
                            if (!dragging && !panningZoomed && !trackpadDragging && moved.getDistance() > viewConfiguration.touchSlop) {
                                when {
                                    mode == DesktopPointerMode.Direct && (curScale > 1.02f || latestKeyboardOpen) -> {
                                        panningZoomed = true
                                    }
                                    mode == DesktopPointerMode.Trackpad && heldMs >= 320L -> {
                                        trackpadDragging = true
                                        haptic.performHapticFeedback(HapticFeedbackType.LongPress)
                                        latestOnInput(
                                            DesktopInputEvent(
                                                kind = "mouse_down",
                                                x = virtualCursor.x.toDouble(),
                                                y = virtualCursor.y.toDouble(),
                                            ),
                                        )
                                    }
                                    else -> {
                                        dragging = true
                                        if (mode == DesktopPointerMode.Direct) {
                                            mapToNormalized(start, curScale, curPan)?.let {
                                                latestOnInput(DesktopInputEvent(kind = "mouse_down", x = it.x.toDouble(), y = it.y.toDouble()))
                                            }
                                        }
                                    }
                                }
                            }

                            if (panningZoomed) {
                                change.consume()
                                val maxX = size.width * (curScale - 1f) / 2f
                                val maxY = size.height * (curScale - 1f) / 2f
                                curPan = Offset(
                                    (curPan.x + delta.x).coerceIn(-maxX, maxX),
                                    (curPan.y + delta.y).coerceIn(
                                        -maxY - if (latestKeyboardOpen) size.height * 0.9f else 0f,
                                        maxY,
                                    ),
                                )
                                latestOnTransformChange(curScale, curPan)
                            } else if (trackpadDragging || (dragging && mode == DesktopPointerMode.Trackpad)) {
                                change.consume()
                                if (rect != Rect.Zero) {
                                    // Trackpad relative movement with gentle acceleration.
                                    val speed = (1f + (delta.getDistance() / 28f).coerceAtMost(1.3f)) / curScale.coerceAtLeast(1f)
                                    val nextX = (virtualCursor.x + (delta.x * speed) / rect.width).coerceIn(0f, 1f)
                                    val nextY = (virtualCursor.y + (delta.y * speed) / rect.height).coerceIn(0f, 1f)
                                    virtualCursor = Offset(nextX, nextY)
                                    latestOnPoint(virtualCursor)
                                    latestOnInput(
                                        DesktopInputEvent(
                                            kind = "mouse_move",
                                            x = virtualCursor.x.toDouble(),
                                            y = virtualCursor.y.toDouble(),
                                        ),
                                    )
                                }
                            } else if (dragging) {
                                change.consume()
                                val point = mapToNormalized(last, curScale, curPan) ?: continue
                                latestOnPoint(point)
                                if (mode == DesktopPointerMode.Scroll) {
                                    val pixelScale = latestFrameWidth / (rect.width * curScale)
                                    val dx = (delta.x * pixelScale).toInt().coerceIn(-1_000, 1_000)
                                    val dy = (delta.y * pixelScale).toInt().coerceIn(-1_000, 1_000)
                                    if (dx != 0 || dy != 0) {
                                        latestOnInput(
                                            DesktopInputEvent(
                                                kind = "scroll",
                                                x = point.x.toDouble(),
                                                y = point.y.toDouble(),
                                                delta = dy,
                                                deltaX = dx,
                                            ),
                                        )
                                    }
                                } else {
                                    latestOnInput(DesktopInputEvent(kind = "mouse_move", x = point.x.toDouble(), y = point.y.toDouble()))
                                }
                            }
                        }
                    }
                },
        )
    }
}

/**
 * TextureView-backed WebRTC VideoSink that composes cleanly inside Compose `Dialog` windows,
 * honours `RoundedCornerShape` clipping, and scales smoothly under `graphicsLayer` zoom/pan
 * without SurfaceView z-order punch-through artifacts.
 */
private class WebRtcTextureViewRenderer(context: Context) : TextureView(context),
    TextureView.SurfaceTextureListener, VideoSink {
    private val eglRenderer = EglRenderer("MoMoDesktopTexture")
    @Volatile private var initialized = false
    @Volatile private var released = false

    init {
        surfaceTextureListener = this
    }

    fun init(sharedContext: EglBase.Context) {
        if (initialized || released) return
        eglRenderer.init(sharedContext, EglBase.CONFIG_PLAIN, GlRectDrawer())
        eglRenderer.setMirror(false)
        initialized = true
        if (isAvailable && surfaceTexture != null) {
            eglRenderer.createEglSurface(surfaceTexture)
            if (width > 0 && height > 0) {
                eglRenderer.setLayoutAspectRatio(width.toFloat() / height.toFloat())
            }
        }
    }

    override fun onFrame(frame: VideoFrame) {
        if (initialized && !released) {
            eglRenderer.onFrame(frame)
        }
    }

    override fun onSurfaceTextureAvailable(surface: SurfaceTexture, width: Int, height: Int) {
        if (initialized && !released) {
            eglRenderer.createEglSurface(surface)
            if (width > 0 && height > 0) {
                eglRenderer.setLayoutAspectRatio(width.toFloat() / height.toFloat())
            }
        }
    }

    override fun onSurfaceTextureSizeChanged(surface: SurfaceTexture, width: Int, height: Int) {
        if (initialized && !released && width > 0 && height > 0) {
            eglRenderer.setLayoutAspectRatio(width.toFloat() / height.toFloat())
        }
    }

    override fun onSurfaceTextureDestroyed(surface: SurfaceTexture): Boolean {
        if (initialized && !released) {
            val latch = CountDownLatch(1)
            eglRenderer.releaseEglSurface { latch.countDown() }
            runCatching { latch.await(500L, TimeUnit.MILLISECONDS) }
        }
        return true
    }

    override fun onSurfaceTextureUpdated(surface: SurfaceTexture) = Unit

    fun release() {
        if (released) return
        released = true
        surfaceTextureListener = null
        if (initialized) {
            runCatching { eglRenderer.release() }
        }
    }
}

@Composable
private fun WebRtcVideoSurface(
    videoTrack: DesktopVideoFeed,
    eglBaseContext: EglBase.Context,
    modifier: Modifier = Modifier,
) {
    val context = LocalContext.current
    val renderer = remember(context, eglBaseContext) { WebRtcTextureViewRenderer(context) }
    DisposableEffect(renderer) {
        renderer.init(eglBaseContext)
        onDispose { renderer.release() }
    }
    DisposableEffect(videoTrack, renderer) {
        videoTrack.attach(renderer)
        onDispose { videoTrack.detach(renderer) }
    }
    androidx.compose.runtime.key(renderer) {
        AndroidView(factory = { renderer }, modifier = modifier)
    }
}

private fun fittedRect(width: Int, height: Int, container: IntSize): Rect {
    if (width <= 0 || height <= 0 || container.width <= 0 || container.height <= 0) return Rect.Zero
    val scale = min(container.width.toFloat() / width, container.height.toFloat() / height)
    val left = (container.width - width * scale) / 2f
    val top = (container.height - height * scale) / 2f
    return Rect(left, top, left + width * scale, top + height * scale)
}

private fun normalize(point: Offset, rect: Rect): Offset? {
    if (rect == Rect.Zero || !rect.contains(point)) return null
    return Offset(
        ((point.x - rect.left) / rect.width).coerceIn(0f, 1f),
        ((point.y - rect.top) / rect.height).coerceIn(0f, 1f),
    )
}

@Composable
private fun permissionText(status: DesktopStatus): String = when {
    !status.approved -> stringResource(R.string.desktop_update_mac)
    !status.screen && !status.input -> stringResource(R.string.desktop_permissions)
    !status.screen -> stringResource(R.string.desktop_screen_permission)
    !status.input -> stringResource(R.string.desktop_input_permission)
    else -> stringResource(R.string.desktop_view_only)
}

@Composable
private fun failureText(failure: DesktopFailure): String = when (failure) {
    DesktopFailure.Revoked -> stringResource(R.string.desktop_pairing_lost)
    DesktopFailure.Permissions -> stringResource(R.string.desktop_permissions)
    DesktopFailure.Busy -> stringResource(R.string.desktop_busy)
    DesktopFailure.Ownership -> stringResource(R.string.desktop_ownership)
    DesktopFailure.Unavailable -> stringResource(R.string.desktop_unavailable)
    DesktopFailure.Network -> stringResource(R.string.desktop_network)
}
