package com.momoagent.android.ui

import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class PairingLifecycleTest {
    @get:Rule val temp = TemporaryFolder()

    @Test
    fun removesAllAccountFilesIncludingDictationAndCacheTemps() {
        val files = temp.newFolder("files")
        val cache = temp.newFolder("cache")
        val paths = listOf(
            File(files, "recordings/session/chunk.m4a"),
            File(files, "context-cache/sources-cache-v1.json"),
            File(files, "vault-blobs/outbox-1.blob"),
            File(cache, "audio-cache/chunk.m4a"),
            File(cache, "audio_playback_cache/play-1.m4a"),
            File(cache, "dictation/speech.m4a"),
            File(cache, "shares/export.md"),
            File(cache, "camera/image.jpg"),
            File(cache, "context-cache-a.json"),
            File(cache, "today-cache-b.json.tmp"),
            File(cache, "momo-video-123.mp4"),
        )
        paths.forEach { it.parentFile!!.mkdirs(); it.writeText("private") }
        val unrelated = File(cache, "unrelated").apply { writeText("keep") }
        repeat(2) { wipePairingFiles(files, cache) }
        paths.forEach { assertFalse(it.exists()) }
        assertTrue(unrelated.exists())
    }

    @Test
    fun passiveRefreshThrottledButExplicitRefreshResetsClock() {
        val refresh = ForegroundRefresh(intervalMs = 100L)
        assertTrue(refresh.shouldRefresh(0))
        assertFalse(refresh.shouldRefresh(0))
        assertFalse(refresh.shouldRefresh(99))
        assertTrue(refresh.shouldRefresh(100))
        assertTrue(refresh.shouldRefresh(110, force = true))
        assertFalse(refresh.shouldRefresh(200))
        assertTrue(refresh.shouldRefresh(210))
    }
}
