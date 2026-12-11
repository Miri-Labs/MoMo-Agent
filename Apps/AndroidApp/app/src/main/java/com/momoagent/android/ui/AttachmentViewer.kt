package com.momoagent.android.ui

import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color as AndroidColor
import android.os.Handler
import android.os.Looper
import android.util.Base64
import android.webkit.JavascriptInterface
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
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
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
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
import java.io.File
import org.json.JSONObject

/**
 * Full-fidelity attachment previewer matching iPhone `AttachmentPresentation.swift`:
 * supports Weekly Wrapped immersive stories, rendered Markdown documents, sandboxed
 * HTML documents, images, and plain text.
 */
@Composable
fun RichAttachmentPreview(
    attachment: AgentAttachment,
    onOpenLink: (String) -> Unit,
    onClose: () -> Unit,
) {
    when {
        attachment.isImmersiveStory && !attachment.text.isNullOrBlank() -> ImmersiveStoryDialog(
            html = attachment.text,
            onOpenLink = { url ->
                onClose()
                onOpenLink(url)
            },
            onClose = onClose,
        )
        attachment.isMarkdownDocument && !attachment.text.isNullOrBlank() -> DocumentViewerDialog(
            title = attachment.name,
            markdown = attachment.text,
            html = null,
            onOpenLink = onOpenLink,
            onClose = onClose,
        )
        attachment.isHTMLDocument && !attachment.text.isNullOrBlank() -> DocumentViewerDialog(
            title = attachment.name,
            markdown = null,
            html = attachment.text,
            onOpenLink = onOpenLink,
            onClose = onClose,
        )
        else -> BasicAttachmentDialog(attachment = attachment, onClose = onClose)
    }
}

@Composable
private fun ImmersiveStoryDialog(
    html: String,
    onOpenLink: (String) -> Unit,
    onClose: () -> Unit,
) {
    val context = LocalContext.current
    val prepared = remember(html) { prepareStoryHtml(html) }
    var webView by remember { mutableStateOf<WebView?>(null) }

    Dialog(
        onDismissRequest = onClose,
        properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false),
    ) {
        Box(
            modifier = Modifier
                .fillMaxSize()
                .background(Color(0xFF111110)),
        ) {
            AndroidView(
                factory = { ctx ->
                    WebView(ctx).apply {
                        setBackgroundColor(AndroidColor.parseColor("#111110"))
                        settings.javaScriptEnabled = true
                        settings.allowFileAccess = false
                        settings.allowContentAccess = false
                        settings.blockNetworkLoads = true
                        settings.domStorageEnabled = false
                        settings.mediaPlaybackRequiresUserGesture = false
                        addJavascriptInterface(
                            AndroidStoryBridge(ctx, onOpenLink),
                            "AndroidStory",
                        )
                        webViewClient = object : WebViewClient() {
                            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                                val url = request.url?.toString().orEmpty()
                                if (url.startsWith("momoagent://", ignoreCase = true) ||
                                    url.startsWith("https://", ignoreCase = true) ||
                                    url.startsWith("http://", ignoreCase = true)
                                ) {
                                    Handler(Looper.getMainLooper()).post { onOpenLink(url) }
                                }
                                return true
                            }

                            override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
                                runCatching { view.destroy() }
                                webView = null
                                return true
                            }
                        }
                        webView = this
                        loadDataWithBaseURL("https://momo.local/", prepared, "text/html", "UTF-8", null)
                    }
                },
                modifier = Modifier.fillMaxSize(),
            )
            IconButton(
                onClick = onClose,
                modifier = Modifier
                    .align(Alignment.TopEnd)
                    .statusBarsPadding()
                    .padding(12.dp)
                    .background(Color.Black.copy(alpha = 0.45f), RoundedCornerShape(20.dp)),
            ) {
                Icon(
                    Icons.Filled.Close,
                    contentDescription = stringResource(R.string.chat_dismiss),
                    tint = Color.White,
                )
            }
        }
    }

    DisposableEffect(Unit) {
        onDispose {
            webView?.removeJavascriptInterface("AndroidStory")
            webView?.stopLoading()
            webView?.destroy()
            webView = null
        }
    }
}

@Composable
private fun DocumentViewerDialog(
    title: String,
    markdown: String?,
    html: String?,
    onOpenLink: (String) -> Unit,
    onClose: () -> Unit,
) {
    val palette = LocalMoMoPalette.current
    val dark = isSystemInDarkTheme()
    var showSource by remember { mutableStateOf(false) }
    var webView by remember { mutableStateOf<WebView?>(null) }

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
                    .padding(horizontal = 16.dp, vertical = 6.dp),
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
                        text = markdown ?: html.orEmpty(),
                        style = MoMoType.metadata,
                        color = palette.ink,
                        modifier = Modifier
                            .fillMaxSize()
                            .verticalScroll(rememberScrollState())
                            .padding(16.dp),
                    )
                }
            } else if (markdown != null) {
                AndroidView(
                    factory = { ctx ->
                        WebView(ctx).apply {
                            setBackgroundColor(AndroidColor.TRANSPARENT)
                            settings.javaScriptEnabled = true
                            settings.allowFileAccess = true
                            settings.allowContentAccess = false
                            settings.blockNetworkLoads = true
                            settings.domStorageEnabled = false
                            val payload = JSONObject()
                                .put("markdown", markdown)
                                .put("dark", dark)
                                .toString()
                            addJavascriptInterface(
                                AndroidDocBridge(
                                    onReady = {
                                        Handler(Looper.getMainLooper()).post {
                                            evaluateJavascript(
                                                "window.MoMoMarkdownDocument && window.MoMoMarkdownDocument.render($payload)",
                                                null,
                                            )
                                        }
                                    },
                                    onLink = { url -> Handler(Looper.getMainLooper()).post { onOpenLink(url) } },
                                ),
                                "AndroidDoc",
                            )
                            webViewClient = object : WebViewClient() {
                                override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean = true

                                override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
                                    runCatching { view.destroy() }
                                    webView = null
                                    return true
                                }
                            }
                            webView = this
                            loadUrl("file:///android_asset/chat/markdown-document.html")
                        }
                    },
                    modifier = Modifier.fillMaxSize(),
                )
            } else {
                val safeHtml = remember(html) { ensureViewportMeta(html.orEmpty()) }
                AndroidView(
                    factory = { ctx ->
                        WebView(ctx).apply {
                            setBackgroundColor(AndroidColor.TRANSPARENT)
                            settings.javaScriptEnabled = true
                            settings.allowFileAccess = false
                            settings.allowContentAccess = false
                            settings.blockNetworkLoads = true
                            settings.domStorageEnabled = false
                            webViewClient = object : WebViewClient() {
                                override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                                    val url = request.url?.toString().orEmpty()
                                    if (url.startsWith("momoagent://", ignoreCase = true) ||
                                        url.startsWith("https://", ignoreCase = true) ||
                                        url.startsWith("http://", ignoreCase = true)
                                    ) {
                                        Handler(Looper.getMainLooper()).post { onOpenLink(url) }
                                    }
                                    return true
                                }

                                override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
                                    runCatching { view.destroy() }
                                    webView = null
                                    return true
                                }
                            }
                            webView = this
                            loadDataWithBaseURL("https://momo.local/", safeHtml, "text/html", "UTF-8", null)
                        }
                    },
                    modifier = Modifier.fillMaxSize(),
                )
            }
        }
    }

    DisposableEffect(showSource) {
        onDispose {
            webView?.removeJavascriptInterface("AndroidDoc")
            webView?.stopLoading()
            webView?.destroy()
            webView = null
        }
    }
}

@Composable
fun MarkdownDocumentWebView(
    markdown: String,
    onOpenLink: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val dark = isSystemInDarkTheme()
    var webView by remember { mutableStateOf<WebView?>(null) }
    val normalized = remember(markdown) { preprocessWikiLinks(markdown) }

    AndroidView(
        factory = { ctx ->
            WebView(ctx).apply {
                setBackgroundColor(AndroidColor.TRANSPARENT)
                settings.javaScriptEnabled = true
                settings.allowFileAccess = true
                settings.allowContentAccess = false
                settings.blockNetworkLoads = true
                settings.domStorageEnabled = false
                val payload = JSONObject()
                    .put("markdown", normalized)
                    .put("dark", dark)
                    .toString()
                addJavascriptInterface(
                    AndroidDocBridge(
                        onReady = {
                            Handler(Looper.getMainLooper()).post {
                                evaluateJavascript(
                                    "window.MoMoMarkdownDocument && window.MoMoMarkdownDocument.render($payload)",
                                    null,
                                )
                            }
                        },
                        onLink = { url -> Handler(Looper.getMainLooper()).post { onOpenLink(url) } },
                    ),
                    "AndroidDoc",
                )
                webViewClient = object : WebViewClient() {
                    override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean = true

                    override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
                        runCatching { view.destroy() }
                        webView = null
                        return true
                    }
                }
                webView = this
                loadUrl("file:///android_asset/chat/markdown-document.html")
            }
        },
        modifier = modifier,
    )

    DisposableEffect(normalized, dark) {
        onDispose {
            webView?.removeJavascriptInterface("AndroidDoc")
            webView?.stopLoading()
            webView?.destroy()
            webView = null
        }
    }
}

private fun preprocessWikiLinks(markdown: String): String =
    Regex("""\[\[([^\]|#]+)(?:#([^\]|]+))?(?:\|([^\]]+))?\]\]""").replace(markdown) { match ->
        val rawTarget = match.groupValues[1].trim()
        val label = match.groupValues[3].trim().ifEmpty { rawTarget.substringAfterLast('/').removeSuffix(".md") }
        val encoded = java.net.URLEncoder.encode(rawTarget, "UTF-8").replace("+", "%20")
        "[$label](momoagent://memory/$encoded)"
    }

@Composable
private fun BasicAttachmentDialog(attachment: AgentAttachment, onClose: () -> Unit) {
    val palette = LocalMoMoPalette.current
    val bitmap = remember(attachment.data, attachment.preview) {
        decodeAttachmentBitmap(attachment.data) ?: decodeAttachmentBitmap(attachment.preview)
    }
    GlassDialog(onDismiss = onClose, title = attachment.name) {
        Column(
            modifier = Modifier
                .heightIn(max = 420.dp)
                .verticalScroll(rememberScrollState()),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            if (bitmap != null) {
                Image(
                    bitmap = bitmap.asImageBitmap(),
                    contentDescription = attachment.name,
                    contentScale = ContentScale.Fit,
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(12.dp)),
                )
            } else if (!attachment.text.isNullOrBlank()) {
                SelectionContainer {
                    Text(attachment.text, style = MoMoType.body, color = palette.ink)
                }
            } else {
                Text(attachment.name, style = MoMoType.body, color = palette.muted)
            }
        }
    }
}

private class AndroidDocBridge(
    private val onReady: () -> Unit,
    private val onLink: (String) -> Unit,
) {
    @JavascriptInterface
    fun postMessage(raw: String) {
        val obj = runCatching { JSONObject(raw) }.getOrNull() ?: return
        when (obj.optString("type")) {
            "ready" -> onReady()
            "link" -> obj.optString("value").takeIf { it.isNotBlank() }?.let(onLink)
        }
    }
}

private class AndroidStoryBridge(
    private val context: Context,
    private val onOpenLink: (String) -> Unit,
) {
    @JavascriptInterface
    fun postMessage(raw: String) {
        val obj = runCatching { JSONObject(raw) }.getOrNull() ?: return
        when (obj.optString("type")) {
            "shareImage" -> {
                val dataUrl = obj.optString("dataURL")
                val filename = obj.optString("filename", "MoMo-Weekly.png")
                shareBase64Image(context, dataUrl, filename)
            }
            "link" -> {
                val url = obj.optString("value")
                if (url.isNotBlank()) Handler(Looper.getMainLooper()).post { onOpenLink(url) }
            }
        }
    }
}

fun shareImageBytes(context: Context, bytes: ByteArray, filename: String, mimeType: String) {
    runCatching {
        val cleanName = filename.replace("/", "-").replace(":", "-").ifBlank { "MoMo-Share.png" }
        val dir = File(context.cacheDir, "shares").apply { mkdirs() }
        val file = File(dir, cleanName)
        file.writeBytes(bytes)
        val uri = FileProvider.getUriForFile(context, "${context.packageName}.fileprovider", file)
        val intent = Intent(Intent.ACTION_SEND).apply {
            type = mimeType
            putExtra(Intent.EXTRA_STREAM, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        val chooser = Intent.createChooser(intent, cleanName).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        context.startActivity(chooser)
    }
}

private fun shareBase64Image(context: Context, dataUrl: String, filename: String) {
    val (mime, prefix) = when {
        dataUrl.startsWith("data:image/png;base64,") -> "image/png" to "data:image/png;base64,"
        dataUrl.startsWith("data:image/jpeg;base64,") -> "image/jpeg" to "data:image/jpeg;base64,"
        else -> return
    }
    val payload = dataUrl.removePrefix(prefix)
    if (payload.length > 14_000_000) return
    val bytes = runCatching { Base64.decode(payload, Base64.DEFAULT) }.getOrNull() ?: return
    Handler(Looper.getMainLooper()).post {
        shareImageBytes(context, bytes, filename, mime)
    }
}

private fun prepareStoryHtml(html: String): String {
    val withViewport = ensureViewportMeta(html)
    val shim = """<script>(function(){window.webkit=window.webkit||{};window.webkit.messageHandlers=window.webkit.messageHandlers||{};window.webkit.messageHandlers.story={postMessage:function(v){if(window.AndroidStory&&window.AndroidStory.postMessage){window.AndroidStory.postMessage(JSON.stringify(v));}}};})();</script>"""
    val headClose = withViewport.indexOf("</head>", ignoreCase = true)
    return if (headClose >= 0) {
        withViewport.substring(0, headClose) + shim + withViewport.substring(headClose)
    } else {
        shim + withViewport
    }
}

private fun ensureViewportMeta(html: String): String {
    if (html.contains("name=\"viewport\"", ignoreCase = true) ||
        html.contains("name='viewport'", ignoreCase = true)
    ) {
        return html
    }
    val meta = """<meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">"""
    val headOpen = html.indexOf("<head>", ignoreCase = true)
    return if (headOpen >= 0) {
        html.substring(0, headOpen + 6) + meta + html.substring(headOpen + 6)
    } else {
        meta + html
    }
}

private fun decodeAttachmentBitmap(base64: String?): Bitmap? {
    val bytes = base64?.let { runCatching { Base64.decode(it, Base64.DEFAULT) }.getOrNull() } ?: return null
    return BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
}
