package com.momoagent.android.ui

import android.content.Context
import android.webkit.CookieManager
import android.webkit.WebStorage
import android.webkit.WebView
import androidx.webkit.WebStorageCompat
import androidx.webkit.WebViewFeature
import java.io.File
import kotlin.coroutines.resume
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext

internal suspend fun clearBrowserData(context: Context) {
    val storage = WebStorage.getInstance()
    if (WebViewFeature.isFeatureSupported(WebViewFeature.DELETE_BROWSING_DATA)) {
        suspendCancellableCoroutine<Unit> { completion ->
            WebStorageCompat.deleteBrowsingData(storage) { completion.resume(Unit) }
        }
        return
    }
    val webView = WebView(context)
    try {
        webView.clearCache(true)
        webView.clearHistory()
    } finally {
        webView.destroy()
    }
    storage.deleteAllData()
    val cookies = CookieManager.getInstance()
    suspendCancellableCoroutine<Unit> { completion ->
        cookies.removeAllCookies { completion.resume(Unit) }
    }
    withContext(Dispatchers.IO) { cookies.flush() }
}

internal fun wipePairingFiles(filesDir: File, cacheDir: File) {
    for (dirName in listOf("recordings", "context-cache", "vault-blobs")) {
        runCatching { File(filesDir, dirName).deleteRecursively() }
    }
    val caches = setOf("audio-cache", "audio_playback_cache", "shares", "camera", "dictation")
    for (child in cacheDir.listFiles().orEmpty()) {
        if (child.name.startsWith("today-cache-") ||
            child.name.startsWith("context-cache-") ||
            child.name.startsWith("momo-video-") ||
            child.name in caches
        ) {
            runCatching { child.deleteRecursively() }
        }
    }
}
