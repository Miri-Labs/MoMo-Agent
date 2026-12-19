package com.momoagent.android.ui

import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color as AndroidColor
import android.os.SystemClock
import android.util.Base64
import android.view.MotionEvent
import android.webkit.JavascriptInterface
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Toast
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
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
    onOpenLink: (String) -> Unit,
    onClose: () -> Unit,
) {
    val text = attachment.text
    when {
        text.isNullOrBlank() -> BasicAttachmentDialog(attachment, onClose)
        attachment.isImmersiveStory -> ImmersiveStoryDialog(text, { url ->
            onClose()
            onOpenLink(url)
        }, onClose)
        attachment.isMarkdownDocument || attachment.isHTMLDocument -> DocumentViewerDialog(
            attachment.name, text, attachment.isMarkdownDocument, onOpenLink, onClose,
        )
        else -> BasicAttachmentDialog(attachment, onClose)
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
    onOpenLink: (String) -> Unit,
    onClose: () -> Unit,
) {
    val palette = LocalMoMoPalette.current
    var showSource by remember(text) { mutableStateOf(false) }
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
                    loadDataWithBaseURL(null, document, "text/html", "UTF-8", null)
                }
            },
            onRelease = { it.destroy() },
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
        val json by produceState<String?>(null) {
            value = withContext(Dispatchers.Default) {
                JSONObject().put("markdown", markdown).put("dark", dark).toString()
            }
        }
        val payload = json
        if (payload != null) AndroidView(
            factory = { ctx ->
                WebView(ctx).apply {
                    setBackgroundColor(AndroidColor.TRANSPARENT)
                    configureSandbox(enableScripts = true)
                    addJavascriptInterface(
                        AndroidDocBridge(
                            onReady = {
                                scope.launch {
                                    evaluateJavascript("window.MoMoMarkdownDocument.render($payload)", null)
                                }
                            },
                            onLink = { url -> scope.launch { currentLink(url) } },
                        ),
                        "AndroidDoc",
                    )
                    loadChatAsset("markdown-document.html") { generation++ }
                }
            },
            onRelease = { it.destroy() },
            modifier = modifier,
        )
    }
}

@Composable
private fun BasicAttachmentDialog(attachment: AgentAttachment, onClose: () -> Unit) {
    val palette = LocalMoMoPalette.current
    val bitmap by produceState<Bitmap?>(null, attachment.data, attachment.preview) {
        value = withContext(Dispatchers.Default) {
            decodeAttachmentBitmap(attachment.data) ?: decodeAttachmentBitmap(attachment.preview)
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

private class AndroidDocBridge(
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
private const val MAX_STORY_MESSAGE = 14_000_000

private class AndroidStoryBridge(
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
    val shim = if (story) {
        """<script>window.webkit={messageHandlers:{story:{postMessage:v=>window.AndroidStory.postMessage(JSON.stringify(v))}}};</script>"""
    } else ""
    return """<!doctype html><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="$policy"><meta name="viewport" content="width=device-width, initial-scale=1">$shim$html"""
}

private fun decodeBase64(value: String): ByteArray? = try {
    Base64.decode(value, Base64.DEFAULT)
} catch (_: IllegalArgumentException) {
    null
}

private const val MAX_PREVIEW_DIMENSION = 2048

private fun decodeAttachmentBitmap(base64: String?): Bitmap? {
    val bytes = base64?.let(::decodeBase64) ?: return null
    val options = BitmapFactory.Options().apply {
        inJustDecodeBounds = true
        inSampleSize = 1
    }
    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
    val maxDimension = maxOf(options.outWidth, options.outHeight)
    while (maxDimension / options.inSampleSize > MAX_PREVIEW_DIMENSION) {
        options.inSampleSize *= 2
    }
    options.inJustDecodeBounds = false
    return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, options)
}
