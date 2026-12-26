package com.momoagent.android.ui

import android.graphics.Color as AndroidColor
import android.os.Handler
import android.os.Looper
import android.view.View
import android.webkit.JavascriptInterface
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.annotation.Keep
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.webkit.WebViewAssetLoader
import androidx.compose.ui.Modifier
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.momoagent.android.remote.ConversationStore
import org.json.JSONObject

data class PressedBubbleInfo(
    val messageID: String,
    val copyText: String,
    val codeText: String?,
)

/**
 * Hosts the iPhone v0.8.38 chat renderer (assets/chat) unchanged apart from the
 * `android-bridge.js` window.webkit shim and Chrome 83 polyfills.
 * Supports streaming `patchTailMessage` fast-path and `setSuspended` lifecycle pausing.
 */
@Composable
fun ChatWebView(
    frame: ConversationStore.RenderFrame,
    onEvent: (type: String, value: JSONObject) -> Unit,
    onLongPressBubble: (PressedBubbleInfo) -> Unit = {},
    modifier: Modifier = Modifier,
) {
    var generation by remember { mutableIntStateOf(0) }
    key(generation) {
        ChatRenderer(frame, onEvent, onLongPressBubble, modifier) { generation++ }
    }
}

@Composable
private fun ChatRenderer(
    frame: ConversationStore.RenderFrame,
    onEvent: (String, JSONObject) -> Unit,
    onLongPressBubble: (PressedBubbleInfo) -> Unit,
    modifier: Modifier,
    onRendererGone: () -> Unit,
) {
    val currentEvent = rememberUpdatedState(onEvent)
    val currentLongPress = rememberUpdatedState(onLongPressBubble)
    val controller = remember { ChatWebController() }
    val lifecycleOwner = LocalLifecycleOwner.current

    SideEffect {
        controller.onEvent = { type, value -> currentEvent.value(type, value) }
        controller.onLongPressBubble = { info -> currentLongPress.value(info) }
    }

    DisposableEffect(lifecycleOwner, controller) {
        val observer = LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_PAUSE, Lifecycle.Event.ON_STOP -> controller.setSuspended(true)
                Lifecycle.Event.ON_RESUME -> controller.setSuspended(false)
                else -> Unit
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose {
            lifecycleOwner.lifecycle.removeObserver(observer)
        }
    }

    AndroidView(
        factory = { context ->
            WebView(context).apply {
                setBackgroundColor(AndroidColor.TRANSPARENT)
                isVerticalScrollBarEnabled = false
                isHorizontalScrollBarEnabled = false
                overScrollMode = View.OVER_SCROLL_NEVER
                configureSandbox(enableScripts = true)
                settings.mediaPlaybackRequiresUserGesture = false
                settings.setSupportZoom(false)
                settings.builtInZoomControls = false
                settings.displayZoomControls = false
                settings.useWideViewPort = true
                settings.loadWithOverviewMode = true
                settings.cacheMode = android.webkit.WebSettings.LOAD_DEFAULT
                addJavascriptInterface(AndroidChatBridge(controller::receive), "AndroidChat")
                setOnLongClickListener {
                    controller.triggerLongPress()
                }
                controller.web = this
                loadChatAsset("index.html") {
                    controller.web = null
                    onRendererGone()
                }
            }
        },
        update = { controller.render(frame) },
        onRelease = { view ->
            if (controller.web === view) {
                controller.web = null
            }
            view.setOnLongClickListener(null)
            view.removeJavascriptInterface("AndroidChat")
            view.stopLoading()
            view.webViewClient = WebViewClient()
            view.destroy()
        },
        modifier = modifier,
    )
}

internal fun WebView.configureSandbox(enableScripts: Boolean) {
    settings.javaScriptEnabled = enableScripts
    settings.allowFileAccess = false
    settings.allowContentAccess = false
    @Suppress("DEPRECATION")
    settings.allowFileAccessFromFileURLs = false
    @Suppress("DEPRECATION")
    settings.allowUniversalAccessFromFileURLs = false
    settings.blockNetworkLoads = true
    settings.domStorageEnabled = false
    @Suppress("DEPRECATION")
    settings.databaseEnabled = false
    @Suppress("DEPRECATION")
    settings.setGeolocationEnabled(false)
    settings.javaScriptCanOpenWindowsAutomatically = false
    settings.setSupportMultipleWindows(false)
}

internal fun WebView.loadChatAsset(
    page: String,
    onLoaded: ((WebView) -> Unit)? = null,
    onRendererGone: () -> Unit,
) {
    val loader = WebViewAssetLoader.Builder()
        .addPathHandler("/assets/", WebViewAssetLoader.AssetsPathHandler(context.applicationContext))
        .build()
    webViewClient = object : WebViewClient() {
        override fun onPageFinished(view: WebView, url: String) {
            onLoaded?.invoke(view)
        }

        override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse =
            loader.shouldInterceptRequest(request.url) ?: WebResourceResponse(null, null, null)

        override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest) = true

        override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
            onRendererGone()
            return true
        }
    }
    loadUrl("https://${WebViewAssetLoader.DEFAULT_DOMAIN}/assets/chat/$page")
}

@Keep
internal class AndroidChatBridge(private val onPostMessage: (String) -> Unit) {
    @JavascriptInterface
    fun postMessage(value: String) = onPostMessage(value)
}

private class ChatWebController {
    var web: WebView? = null
    var onEvent: ((String, JSONObject) -> Unit)? = null
    var onLongPressBubble: ((PressedBubbleInfo) -> Unit)? = null
    private var ready = false
    private var opened = false
    private var suspended = false
    private var pendingFrame: ConversationStore.RenderFrame? = null
    private var renderedStructureKey: String? = null
    private var lastFullPayload: String? = null
    @Volatile
    private var lastPressed: PressedBubbleInfo? = null

    fun render(frame: ConversationStore.RenderFrame) {
        if (frame.fullPayload == lastFullPayload && ready) return
        pendingFrame = frame
        if (ready) flush()
    }

    fun setSuspended(value: Boolean) {
        if (suspended == value) return
        suspended = value
        val w = web ?: return
        if (value) {
            if (ready) {
                w.evaluateJavascript(
                    "window.MoMoChat && window.MoMoChat.setSuspended && window.MoMoChat.setSuspended(true)",
                    null,
                )
            }
            w.onPause()
        } else {
            w.onResume()
            if (ready) {
                w.evaluateJavascript(
                    "window.MoMoChat && window.MoMoChat.setSuspended && window.MoMoChat.setSuspended(false)",
                    null,
                )
                flush()
            }
        }
    }

    fun triggerLongPress(): Boolean {
        val info = lastPressed ?: return false
        if (info.copyText.isBlank() && info.codeText.isNullOrBlank()) return false
        onLongPressBubble?.invoke(info)
        return true
    }

    fun receive(raw: String) {
        val message = runCatching { JSONObject(raw) }.getOrNull() ?: return
        val type = message.optString("type")
        if (type == "ready") {
            Handler(Looper.getMainLooper()).post {
                ready = true
                flush(forceFull = true)
                if (!opened) {
                    opened = true
                    web?.evaluateJavascript(
                        "window.MoMoChat && window.MoMoChat.openChat && window.MoMoChat.openChat()",
                        null,
                    )
                }
                if (suspended) {
                    web?.evaluateJavascript(
                        "window.MoMoChat && window.MoMoChat.setSuspended && window.MoMoChat.setSuspended(true)",
                        null,
                    )
                }
            }
            return
        }
        val rawValue = message.opt("value")
        val value = rawValue as? JSONObject ?: JSONObject().put("value", rawValue)
        if (type == "androidCopyTarget") {
            lastPressed = if (value.optBoolean("hit", false)) {
                PressedBubbleInfo(
                    messageID = value.optString("messageID"),
                    copyText = value.optString("copyText"),
                    codeText = value.optString("codeText").takeIf { it.isNotBlank() },
                )
            } else {
                null
            }
            return
        }
        if (type in setOf("bubbleRegions", "syncEntryScroll", "cancelEntryScroll")) {
            return
        }
        Handler(Looper.getMainLooper()).post { if (web != null) onEvent?.invoke(type, value) }
    }

    private fun flush(forceFull: Boolean = false) {
        val frame = pendingFrame ?: return
        val w = web ?: return
        if (!forceFull &&
            renderedStructureKey != null &&
            renderedStructureKey == frame.structureKey &&
            frame.tailPatch != null
        ) {
            val tail = jsJsonArgument(frame.tailPatch)
            val fallbackFull = frame.fullPayload
            lastFullPayload = fallbackFull
            w.evaluateJavascript(
                "window.MoMoChat && window.MoMoChat.patchTailMessage ? window.MoMoChat.patchTailMessage($tail) : false",
            ) { result ->
                if (web === w && pendingFrame === frame && result != "true") {
                    renderedStructureKey = frame.structureKey
                    renderFull(w, fallbackFull)
                }
            }
            return
        }
        renderedStructureKey = frame.structureKey
        lastFullPayload = frame.fullPayload
        renderFull(w, frame.fullPayload)
    }

    private fun renderFull(view: WebView, payload: String) {
        view.evaluateJavascript("window.MoMoChat && window.MoMoChat.render(${jsJsonArgument(payload)})", null)
    }
}

internal fun jsJsonArgument(payload: String): String {
    val quoted = JSONObject.quote(payload)
        .replace("\u2028", "\\u2028")
        .replace("\u2029", "\\u2029")
    return "JSON.parse($quoted)"
}
