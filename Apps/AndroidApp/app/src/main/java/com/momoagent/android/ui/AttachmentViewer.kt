package com.momoagent.android.ui

import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color as AndroidColor
import android.net.Uri
import android.os.SystemClock
import android.util.Base64
import android.view.MotionEvent
import android.webkit.JavascriptInterface
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Toast
import android.widget.VideoView
import androidx.annotation.Keep
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Pause
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.core.content.FileProvider
import com.momoagent.android.R
import com.momoagent.android.data.AgentAttachment
import com.momoagent.android.data.AgentLink
import com.momoagent.android.data.parseAgentLink
import java.io.File
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject

@Composable
fun RichAttachmentPreview(
    attachment: AgentAttachment,
    action: String = "preview",
    loadRemoteBytes: suspend (AgentAttachment) -> ByteArray? = { null },
    onOpenLink: (String) -> Unit,
    onClose: () -> Unit,
) {
    val context = LocalContext.current
    val palette = LocalMoMoPalette.current
    val needsTextFetch = attachment.text.isNullOrBlank() &&
        attachment.assetSha256 != null &&
        !attachment.isVideoDocument &&
        attachment.kind != "image" &&
        isTextLikeAttachment(attachment)
    val needsBinaryFetch = attachment.assetSha256 != null &&
        attachment.data == null &&
        (action == "export" || attachment.isVideoDocument || attachment.kind == "image")

    var remoteBytes by remember(attachment.id, attachment.assetSha256) { mutableStateOf<ByteArray?>(null) }
    var remoteText by remember(attachment.id, attachment.assetSha256, attachment.text) { mutableStateOf(attachment.text) }
    var loadingRemote by remember(attachment.id, attachment.assetSha256, action) {
        mutableStateOf(needsTextFetch || (needsBinaryFetch && (action == "export" || attachment.isVideoDocument)))
    }
    var loadFailed by remember(attachment.id, attachment.assetSha256, action) { mutableStateOf(false) }
    var reloadNonce by remember(attachment.id, attachment.assetSha256, action) { mutableIntStateOf(0) }
    var exportedOnce by remember(attachment.id, action) { mutableStateOf(false) }

    LaunchedEffect(attachment.id, attachment.assetSha256, action, reloadNonce) {
        if (needsTextFetch || needsBinaryFetch) {
            loadingRemote = true
            loadFailed = false
            val fetched = resolveFetchedAttachmentBytes(loadRemoteBytes(attachment))
            if (fetched != null) {
                remoteBytes = fetched
                if (needsTextFetch) {
                    remoteText = runCatching { fetched.toString(Charsets.UTF_8) }.getOrNull()
                }
            } else {
                loadFailed = true
            }
            loadingRemote = false
        }
        if (action == "export" && !exportedOnce) {
            exportedOnce = true
            val payload = resolveExportPayload(attachment, remoteBytes, remoteText)
            if (payload != null && payload.isNotEmpty()) {
                shareAttachmentBytes(context, payload, attachment.name, attachment.mediaType)
            } else {
                val errorMessage = if (loadFailed) R.string.chat_load_failed else R.string.chat_attachment_invalid
                Toast.makeText(context, errorMessage, Toast.LENGTH_SHORT).show()
            }
            onClose()
        }
    }

    val hasLocalContent = hasLocalPreviewOrPayload(attachment, remoteBytes, remoteText)
    if (action == "export" || (loadingRemote && !hasLocalContent)) {
        GlassDialog(
            onDismiss = onClose,
            title = attachment.name.ifBlank { stringResource(R.string.attachment_preview) },
        ) {
            Box(
                modifier = Modifier.fillMaxWidth().height(120.dp),
                contentAlignment = Alignment.Center,
            ) {
                CircularProgressIndicator(modifier = Modifier.size(22.dp), strokeWidth = 2.dp, color = palette.muted)
            }
        }
        return
    }

    if (loadFailed && !hasLocalContent) {
        GlassDialog(
            onDismiss = onClose,
            title = attachment.name.ifBlank { stringResource(R.string.attachment_preview) },
            confirmLabel = stringResource(R.string.chat_retry),
            onConfirm = { reloadNonce += 1 },
            dismissLabel = stringResource(R.string.settings_cancel),
        ) {
            Text(stringResource(R.string.chat_load_failed), style = MoMoType.body, color = palette.muted)
        }
        return
    }

    val resolved = if (remoteText != attachment.text) attachment.copy(text = remoteText) else attachment
    val text = resolved.text
    when {
        resolved.isVideoDocument -> VideoAttachmentDialog(
            attachment = resolved,
            inlineOrRemoteBytes = remoteBytes ?: resolved.data?.let(::decodeBase64),
            loading = loadingRemote,
            onClose = onClose,
        )
        action == "source" && !text.isNullOrBlank() -> DocumentViewerDialog(
            title = resolved.name,
            text = text,
            markdown = resolved.isMarkdownDocument,
            initialShowSource = true,
            onOpenLink = onOpenLink,
            onClose = onClose,
        )
        !text.isNullOrBlank() && resolved.isImmersiveStory -> ImmersiveStoryDialog(
            html = text,
            onOpenLink = { url ->
                onClose()
                onOpenLink(url)
            },
            onClose = onClose,
        )
        !text.isNullOrBlank() && (resolved.isMarkdownDocument || resolved.isHTMLDocument) -> DocumentViewerDialog(
            title = resolved.name,
            text = text,
            markdown = resolved.isMarkdownDocument,
            initialShowSource = false,
            onOpenLink = onOpenLink,
            onClose = onClose,
        )
        else -> BasicAttachmentDialog(resolved, remoteBytes, onClose)
    }
}

internal fun hasUsablePreviewFallback(attachment: AgentAttachment): Boolean =
    attachment.kind == "image" && !attachment.isVideoDocument && !attachment.preview.isNullOrBlank()

internal fun resolveFetchedAttachmentBytes(fetched: ByteArray?): ByteArray? =
    fetched?.takeIf { it.isNotEmpty() }

internal fun hasLocalPreviewOrPayload(
    attachment: AgentAttachment,
    remoteBytes: ByteArray?,
    remoteText: String?,
): Boolean =
    !remoteText.isNullOrBlank() ||
        (remoteBytes != null && remoteBytes.isNotEmpty()) ||
        !attachment.data.isNullOrBlank() ||
        hasUsablePreviewFallback(attachment)

internal fun resolveExportPayload(
    attachment: AgentAttachment,
    remoteBytes: ByteArray?,
    remoteText: String?,
    decodeInlineData: (String) -> ByteArray? = ::decodeBase64,
): ByteArray? =
    remoteBytes?.takeIf { it.isNotEmpty() }
        ?: attachment.data?.let(decodeInlineData)?.takeIf { it.isNotEmpty() }
        ?: remoteText?.takeIf { it.isNotEmpty() }?.toByteArray(Charsets.UTF_8)

private fun isTextLikeAttachment(item: AgentAttachment): Boolean {
    if (item.isHTMLDocument || item.isMarkdownDocument) return true
    val mime = item.mediaType.lowercase()
    val ext = item.name.substringAfterLast('.', "").lowercase()
    return mime.startsWith("text/") ||
        mime in setOf("application/json", "application/xml", "application/javascript", "application/x-yaml") ||
        ext in setOf("txt", "json", "csv", "tsv", "xml", "yaml", "yml", "log", "py", "kt", "swift", "js", "ts")
}

@Composable
private fun VideoAttachmentDialog(
    attachment: AgentAttachment,
    inlineOrRemoteBytes: ByteArray?,
    loading: Boolean,
    onClose: () -> Unit,
) {
    val context = LocalContext.current
    val palette = LocalMoMoPalette.current
    var videoFile by remember(attachment.id) { mutableStateOf<File?>(null) }
    var playing by remember(attachment.id) { mutableStateOf(true) }
    var videoViewRef by remember { mutableStateOf<VideoView?>(null) }

    DisposableEffect(attachment.id) {
        onDispose {
            runCatching { videoViewRef?.stopPlayback() }
            videoViewRef = null
            videoFile?.delete()
        }
    }

    LaunchedEffect(attachment.id, inlineOrRemoteBytes) {
        val bytes = inlineOrRemoteBytes ?: return@LaunchedEffect
        if (bytes.isEmpty() || videoFile != null) return@LaunchedEffect
        val ext = attachment.name.substringAfterLast('.', "").lowercase()
            .takeIf { it in AgentAttachment.VIDEO_EXTENSIONS } ?: "mp4"
        var tempFile: File? = null
        try {
            val written = withContext(Dispatchers.IO) {
                File.createTempFile("momo-video-", ".$ext", context.cacheDir).also { file ->
                    tempFile = file
                    file.writeBytes(bytes)
                }
            }
            videoFile = written
        } catch (error: CancellationException) {
            tempFile?.let { f -> runCatching { f.delete() } }
            throw error
        } catch (_: Exception) {
            tempFile?.let { f -> runCatching { f.delete() } }
        }
    }

    GlassDialog(
        onDismiss = onClose,
        title = attachment.name.ifBlank { stringResource(R.string.attachment_preview) },
    ) {
        val file = videoFile
        when {
            file != null -> {
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(260.dp)
                        .clip(RoundedCornerShape(16.dp))
                        .background(Color.Black),
                ) {
                    AndroidView(
                        factory = { ctx ->
                            VideoView(ctx).apply {
                                videoViewRef = this
                                setVideoURI(Uri.fromFile(file))
                                setOnPreparedListener { mp ->
                                    mp.isLooping = false
                                    start()
                                    playing = true
                                }
                                setOnCompletionListener { playing = false }
                            }
                        },
                        onRelease = { view ->
                            runCatching { view.stopPlayback() }
                            if (videoViewRef === view) videoViewRef = null
                        },
                        modifier = Modifier.fillMaxSize().clickable {
                            val v = videoViewRef ?: return@clickable
                            if (v.isPlaying) {
                                v.pause()
                                playing = false
                            } else {
                                v.start()
                                playing = true
                            }
                        },
                    )
                    Box(
                        modifier = Modifier
                            .align(Alignment.BottomEnd)
                            .padding(10.dp)
                            .size(34.dp)
                            .clip(CircleShape)
                            .background(Color.Black.copy(alpha = 0.55f))
                            .clickable {
                                val v = videoViewRef ?: return@clickable
                                if (v.isPlaying) {
                                    v.pause()
                                    playing = false
                                } else {
                                    v.start()
                                    playing = true
                                }
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        Icon(
                            imageVector = if (playing) Icons.Filled.Pause else Icons.Filled.PlayArrow,
                            contentDescription = null,
                            tint = Color.White,
                            modifier = Modifier.size(18.dp),
                        )
                    }
                }
            }
            loading -> {
                Box(
                    modifier = Modifier.fillMaxWidth().height(120.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    CircularProgressIndicator(modifier = Modifier.size(22.dp), strokeWidth = 2.dp, color = palette.muted)
                }
            }
            else -> Text(attachment.name, style = MoMoType.body, color = palette.muted)
        }
    }
}

@Composable
private fun ImmersiveStoryDialog(
    html: String,
    onOpenLink: (String) -> Unit,
    onClose: () -> Unit,
) {
    Dialog(
        onDismissRequest = onClose,
        properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false),
    ) {
        Box(Modifier.fillMaxSize().background(Color(0xFF111110))) {
            HtmlAttachment(html, story = true, onOpenLink = onOpenLink)
            IconButton(
                onClick = onClose,
                modifier = Modifier.align(Alignment.TopEnd).statusBarsPadding().padding(12.dp)
                    .background(Color.Black.copy(alpha = 0.45f), RoundedCornerShape(20.dp)),
            ) {
                Icon(Icons.Filled.Close, stringResource(R.string.chat_dismiss), tint = Color.White)
            }
        }
    }
}

@Composable
private fun DocumentViewerDialog(
    title: String,
    text: String,
    markdown: Boolean,
    initialShowSource: Boolean = false,
    onOpenLink: (String) -> Unit,
    onClose: () -> Unit,
) {
    val palette = LocalMoMoPalette.current
    var showSource by remember(text, initialShowSource) { mutableStateOf(initialShowSource) }
    Dialog(
        onDismissRequest = onClose,
        properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false),
    ) {
        Column(Modifier.fillMaxSize().background(palette.canvas).safeDrawingPadding()) {
            Row(
                modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = title,
                    style = MoMoType.subheading,
                    color = palette.ink,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f),
                )
                TextButton(onClick = { showSource = !showSource }) {
                    Text(
                        text = stringResource(if (showSource) R.string.attachment_rendered else R.string.attachment_source),
                        style = MoMoType.metadata,
                        color = palette.muted,
                    )
                }
                GlassIconButton(Icons.Filled.Close, stringResource(R.string.chat_dismiss), onClose)
            }
            if (showSource) {
                SelectionContainer {
                    Text(
                        text = text,
                        style = MoMoType.metadata,
                        color = palette.ink,
                        modifier = Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(16.dp),
                    )
                }
            } else if (markdown) {
                MarkdownDocumentWebView(text, onOpenLink, Modifier.fillMaxSize())
            } else {
                HtmlAttachment(text, story = false, onOpenLink = onOpenLink)
            }
        }
    }
}

@Composable
private fun HtmlAttachment(html: String, story: Boolean, onOpenLink: (String) -> Unit) {
    val currentLink by rememberUpdatedState(onOpenLink)
    var generation by remember { mutableIntStateOf(0) }
    key(html, story, generation) {
        val scope = rememberCoroutineScope()
        val prepared by produceState<String?>(null) {
            value = withContext(Dispatchers.Default) { prepareAttachmentHtml(html, story) }
        }
        val document = prepared
        if (document != null) AndroidView(
            factory = { ctx ->
                WebView(ctx).apply {
                    setBackgroundColor(AndroidColor.TRANSPARENT)
                    configureSandbox(enableScripts = story)
                    settings.setSupportZoom(!story)
                    settings.builtInZoomControls = !story
                    settings.displayZoomControls = false
                    if (story) {
                        val bridge = AndroidStoryBridge(
                            onLink = { url -> scope.launch { currentLink(url) } },
                            onShare = { bytes, filename, mime ->
                                scope.launch { shareImageBytes(ctx, bytes, filename, mime) }
                            },
                        )
                        setOnTouchListener { _, event ->
                            if (event.actionMasked == MotionEvent.ACTION_UP) bridge.recordTap()
                            false
                        }
                        addJavascriptInterface(bridge, "AndroidStory")
                    }
                    webViewClient = object : WebViewClient() {
                        override fun shouldInterceptRequest(
                            view: WebView,
                            request: WebResourceRequest,
                        ): WebResourceResponse? {
                            val scheme = request.url.scheme?.lowercase()
                            if (scheme != "about" && scheme != "data") {
                                return WebResourceResponse(null, null, null)
                            }
                            return super.shouldInterceptRequest(view, request)
                        }

                        override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                            val url = request.url.toString()
                            if (request.isForMainFrame && request.hasGesture() && isAttachmentLink(url)) {
                                currentLink(url)
                            }
                            return true
                        }

                        override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
                            generation++
                            return true
                        }
                    }
                    loadDataWithBaseURL("about:blank", document, "text/html", "UTF-8", null)
                }
            },
            onRelease = { view ->
                view.setOnTouchListener(null)
                view.removeJavascriptInterface("AndroidStory")
                view.stopLoading()
                view.webViewClient = WebViewClient()
                view.destroy()
            },
            modifier = Modifier.fillMaxSize(),
        )
    }
}

@Composable
fun MarkdownDocumentWebView(
    markdown: String,
    onOpenLink: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val dark = isSystemInDarkTheme()
    val currentLink by rememberUpdatedState(onOpenLink)
    var generation by remember { mutableIntStateOf(0) }
    key(markdown, dark, generation) {
        val scope = rememberCoroutineScope()
        var activeView by remember { mutableStateOf<WebView?>(null) }
        val json by produceState<String?>(null) {
            value = withContext(Dispatchers.Default) {
                JSONObject().put("markdown", markdown).put("dark", dark).toString()
            }
        }
        val payload = json
        if (payload != null) AndroidView(
            factory = { ctx ->
                WebView(ctx).apply {
                    activeView = this
                    setBackgroundColor(AndroidColor.TRANSPARENT)
                    configureSandbox(enableScripts = true)
                    settings.setSupportZoom(false)
                    settings.builtInZoomControls = false
                    settings.displayZoomControls = false
                    addJavascriptInterface(
                        AndroidDocBridge(
                            onReady = {
                                scope.launch {
                                    if (activeView === this@apply) {
                                        evaluateJavascript(
                                            "window.MoMoMarkdownDocument && window.MoMoMarkdownDocument.render(${jsJsonArgument(payload)})",
                                            null,
                                        )
                                    }
                                }
                            },
                            onLink = { url -> scope.launch { currentLink(url) } },
                        ),
                        "AndroidDoc",
                    )
                    loadChatAsset("markdown-document.html") {
                        if (activeView === this) activeView = null
                        generation++
                    }
                }
            },
            onRelease = { view ->
                if (activeView === view) activeView = null
                view.removeJavascriptInterface("AndroidDoc")
                view.stopLoading()
                view.webViewClient = WebViewClient()
                view.destroy()
            },
            modifier = modifier,
        )
    }
}

@Composable
private fun BasicAttachmentDialog(
    attachment: AgentAttachment,
    remoteBytes: ByteArray? = null,
    onClose: () -> Unit,
) {
    val palette = LocalMoMoPalette.current
    val bitmap by produceState<Bitmap?>(null, attachment.data, attachment.preview, remoteBytes) {
        value = withContext(Dispatchers.Default) {
            remoteBytes?.let(::decodeAttachmentBitmapBytes)
                ?: decodeAttachmentBitmap(attachment.data)
                ?: decodeAttachmentBitmap(attachment.preview)
        }
    }
    GlassDialog(onDismiss = onClose, title = attachment.name) {
        Column(
            modifier = Modifier.heightIn(max = 420.dp).verticalScroll(rememberScrollState()),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            val image = bitmap
            if (image != null) {
                Image(
                    bitmap = image.asImageBitmap(),
                    contentDescription = attachment.name,
                    contentScale = ContentScale.Fit,
                    modifier = Modifier.fillMaxWidth().clip(RoundedCornerShape(12.dp)),
                )
            } else if (!attachment.text.isNullOrBlank()) {
                SelectionContainer { Text(attachment.text, style = MoMoType.body, color = palette.ink) }
            } else {
                Text(attachment.name, style = MoMoType.body, color = palette.muted)
            }
        }
    }
}

internal fun isAttachmentLink(url: String): Boolean = parseAgentLink(url) != AgentLink.Unavailable

@Keep
internal class AndroidDocBridge(
    private val onReady: () -> Unit,
    private val onLink: (String) -> Unit,
) {
    @JavascriptInterface
    fun postMessage(raw: String) {
        val obj = runCatching { JSONObject(raw) }.getOrNull() ?: return
        when (obj.optString("type")) {
            "ready" -> onReady()
            "link" -> obj.optString("value").takeIf(::isAttachmentLink)?.let(onLink)
        }
    }
}

private const val STORY_ACTION_WINDOW_MS = 2_000L
private const val MAX_STORY_MESSAGE = 70_000_000

@Keep
internal class AndroidStoryBridge(
    private val onLink: (String) -> Unit,
    private val onShare: (ByteArray, String, String) -> Unit,
) {
    private val tap = AtomicLong(-1)

    fun recordTap() = tap.set(SystemClock.elapsedRealtime())

    @JavascriptInterface
    fun postMessage(raw: String) {
        val lastTap = tap.getAndSet(-1)
        if (lastTap < 0 || SystemClock.elapsedRealtime() - lastTap > STORY_ACTION_WINDOW_MS ||
            raw.length > MAX_STORY_MESSAGE
        ) return
        val obj = runCatching { JSONObject(raw) }.getOrNull() ?: return
        when (obj.optString("type")) {
            "link" -> obj.optString("value").takeIf(::isAttachmentLink)?.let(onLink)
            "shareImage" -> {
                val data = obj.optString("dataURL")
                val mime = when (data.substringBefore(',')) {
                    "data:image/png;base64" -> "image/png"
                    "data:image/jpeg;base64" -> "image/jpeg"
                    else -> return
                }
                val bytes = decodeBase64(data.substringAfter(',', "")) ?: return
                val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
                if (bounds.outMimeType != mime || bounds.outWidth <= 0 || bounds.outHeight <= 0) return
                onShare(bytes, obj.optString("filename", "MoMo-Weekly.png"), mime)
            }
        }
    }
}

internal fun safeShareName(filename: String, mimeType: String): String {
    val stem = filename.substringBeforeLast('.').take(96).replace(Regex("[^A-Za-z0-9_-]+"), "-")
        .trim('-').ifBlank { "MoMo-Share" }
    return stem + if (mimeType == "image/jpeg") ".jpg" else ".png"
}

private fun safeExportFileName(filename: String, mimeType: String): String {
    val rawStem = filename.substringBeforeLast('.', filename).take(96)
        .replace(Regex("""[\\/:*?"<>|\u0000-\u001F]+"""), "-")
        .trim('-', ' ', '.')
        .ifBlank { "MoMo-Attachment" }
    val rawExt = filename.substringAfterLast('.', "")
        .lowercase()
        .replace(Regex("[^a-z0-9]+"), "")
        .take(10)
    val ext = rawExt.ifBlank {
        when {
            mimeType.contains("html", ignoreCase = true) -> "html"
            mimeType.contains("markdown", ignoreCase = true) -> "md"
            mimeType.contains("json", ignoreCase = true) -> "json"
            mimeType.contains("png", ignoreCase = true) -> "png"
            mimeType.contains("jpeg", ignoreCase = true) || mimeType.contains("jpg", ignoreCase = true) -> "jpg"
            mimeType.contains("mp4", ignoreCase = true) -> "mp4"
            mimeType.startsWith("text/", ignoreCase = true) -> "txt"
            else -> "bin"
        }
    }
    return "$rawStem.$ext"
}

private suspend fun shareAttachmentBytes(context: Context, bytes: ByteArray, filename: String, mimeType: String) {
    val cleanName = safeExportFileName(filename, mimeType)
    val shareMime = mimeType.ifBlank { "application/octet-stream" }
    try {
        val uri = withContext(Dispatchers.IO) {
            val dir = File(context.cacheDir, "shares").apply { mkdirs() }
            val file = File(dir, cleanName)
            file.writeBytes(bytes)
            FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file)
        }
        val intent = Intent(Intent.ACTION_SEND).apply {
            type = shareMime
            putExtra(Intent.EXTRA_STREAM, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        context.startActivity(Intent.createChooser(intent, cleanName).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (_: Exception) {
        Toast.makeText(context, R.string.chat_attachment_invalid, Toast.LENGTH_SHORT).show()
    }
}

suspend fun shareImageBytes(context: Context, bytes: ByteArray, filename: String, mimeType: String) {
    val cleanName = safeShareName(filename, mimeType)
    try {
        val uri = withContext(Dispatchers.IO) {
            val dir = File(context.cacheDir, "shares").apply { mkdirs() }
            val file = File(dir, cleanName)
            file.writeBytes(bytes)
            FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file)
        }
        val intent = Intent(Intent.ACTION_SEND).apply {
            type = mimeType
            putExtra(Intent.EXTRA_STREAM, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        context.startActivity(Intent.createChooser(intent, cleanName).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (_: Exception) {
        Toast.makeText(context, R.string.chat_attachment_invalid, Toast.LENGTH_SHORT).show()
    }
}

internal fun prepareAttachmentHtml(html: String, story: Boolean): String {
    // Install policy before any author-supplied tag. Only interactive stories need inline scripts.
    val scripts = if (story) "'unsafe-inline'" else "'none'"
    val policy = "default-src 'none'; script-src $scripts; style-src 'unsafe-inline'; img-src data:; " +
        "font-src data:; media-src data:; frame-src 'none'; connect-src 'none'; base-uri 'none'; form-action 'none'"
    val viewport = if (story) {
        "width=device-width, initial-scale=1, minimum-scale=1, maximum-scale=1, user-scalable=no"
    } else {
        "width=device-width, initial-scale=1"
    }
    val shim = if (story) {
        """<script>window.webkit={messageHandlers:{story:{postMessage:v=>window.AndroidStory.postMessage(JSON.stringify(v))}}};</script>"""
    } else ""
    return """<!doctype html><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="$policy"><meta name="viewport" content="$viewport">$shim$html"""
}

private fun decodeBase64(value: String): ByteArray? = try {
    Base64.decode(value, Base64.DEFAULT)
} catch (_: IllegalArgumentException) {
    null
}

private const val MAX_PREVIEW_DIMENSION = 2048

private fun decodeAttachmentBitmap(base64: String?): Bitmap? =
    base64?.let(::decodeBase64)?.let(::decodeAttachmentBitmapBytes)

private fun decodeAttachmentBitmapBytes(bytes: ByteArray): Bitmap? {
    val options = BitmapFactory.Options().apply {
        inJustDecodeBounds = true
        inSampleSize = 1
    }
    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
    val maxDimension = maxOf(options.outWidth, options.outHeight)
    if (maxDimension <= 0) return null
    while (maxDimension / options.inSampleSize > MAX_PREVIEW_DIMENSION) {
        options.inSampleSize *= 2
    }
    options.inJustDecodeBounds = false
    return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
}
