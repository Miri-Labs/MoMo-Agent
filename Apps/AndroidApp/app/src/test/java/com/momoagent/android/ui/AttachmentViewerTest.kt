package com.momoagent.android.ui

import com.momoagent.android.data.AgentAttachment
import java.util.Base64
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AttachmentViewerTest {
    private val jvmBase64Decode: (String) -> ByteArray? = { value ->
        runCatching { Base64.getDecoder().decode(value) }.getOrNull()
    }

    @Test
    fun attachmentLinksMustMatchSupportedRoutes() {
        assertTrue(isAttachmentLink("momoagent://memory/a%20b%2FC%2B%2B.md"))
        assertTrue(isAttachmentLink("https://example.org"))
        for (url in listOf("file:///tmp", "content://files", "javascript:alert(1)", "intent://x",
            "momoagent://unknown/note", "momoagent://memory/%2E%2E%2Fnote", "https:///missing-host")) {
            assertFalse(url, isAttachmentLink(url))
        }
    }

    @Test
    fun authorMarkupCannotPrecedePreviewPolicy() {
        val markup = "<script>run()</script><head><base href='https://example.org/'></head>"
        for (story in listOf(false, true)) {
            val html = prepareAttachmentHtml(markup, story)
            val prefix = html.substringBefore(markup)
            assertTrue(html.endsWith(markup))
            assertTrue(prefix.contains("Content-Security-Policy"))
            for (directive in listOf("default-src", "base-uri", "form-action", "connect-src", "frame-src")) {
                assertTrue(prefix.contains("$directive 'none'"))
            }
            assertEquals(story, prefix.contains("AndroidStory"))
            assertEquals(!story, prefix.contains("script-src 'none'"))
        }
    }

    @Test
    fun shareNamesAreSingleBoundedImageFilenames() {
        assertEquals("MoMo-Share.png", safeShareName("..", "image/png"))
        assertEquals("Weekly.jpg", safeShareName("Weekly.png", "image/jpeg"))
        for (name in listOf("../../a.png", "..\\..\\a.png", "hidden..html", "x".repeat(500), "a\u0000b")) {
            val result = safeShareName(name, "image/png")
            assertTrue(result.matches(Regex("[A-Za-z0-9_-]{1,96}\\.png")))
        }
    }

    @Test
    fun exportPayloadNeverFallsBackToPreviewPosterOrThumbnail() {
        val posterBase64 = Base64.getEncoder().encodeToString("jpeg-poster".toByteArray())
        val inlineBase64 = Base64.getEncoder().encodeToString("mp4-inline".toByteArray())

        val remoteVideoWithPoster = AgentAttachment(
            id = "vid-1",
            name = "clip.mp4",
            kind = "document",
            mediaType = "video/mp4",
            byteCount = 4_096,
            preview = posterBase64,
            assetSha256 = "a".repeat(64),
        )
        assertNull(
            resolveExportPayload(
                attachment = remoteVideoWithPoster,
                remoteBytes = null,
                remoteText = null,
                decodeInlineData = jvmBase64Decode,
            ),
        )
        val fetchedVideo = "real-mp4-bytes".toByteArray()
        assertArrayEquals(
            fetchedVideo,
            resolveExportPayload(
                attachment = remoteVideoWithPoster,
                remoteBytes = fetchedVideo,
                remoteText = null,
                decodeInlineData = jvmBase64Decode,
            ),
        )
        val inlineVideo = remoteVideoWithPoster.copy(data = inlineBase64)
        assertArrayEquals(
            "mp4-inline".toByteArray(),
            resolveExportPayload(
                attachment = inlineVideo,
                remoteBytes = null,
                remoteText = null,
                decodeInlineData = jvmBase64Decode,
            ),
        )

        val remoteImageWithThumb = AgentAttachment(
            id = "img-1",
            name = "photo.jpg",
            kind = "image",
            mediaType = "image/jpeg",
            byteCount = 2_048,
            preview = posterBase64,
            assetSha256 = "b".repeat(64),
        )
        assertNull(
            resolveExportPayload(
                attachment = remoteImageWithThumb,
                remoteBytes = null,
                remoteText = null,
                decodeInlineData = jvmBase64Decode,
            ),
        )

        val remoteStory = AgentAttachment(
            id = "story-1",
            name = "weekly.html",
            kind = "document",
            mediaType = "text/html",
            byteCount = 1_024,
            preview = posterBase64,
            assetSha256 = "c".repeat(64),
            presentation = "story",
        )
        assertNull(
            resolveExportPayload(
                attachment = remoteStory,
                remoteBytes = null,
                remoteText = null,
                decodeInlineData = jvmBase64Decode,
            ),
        )
        assertArrayEquals(
            "<html>story</html>".toByteArray(Charsets.UTF_8),
            resolveExportPayload(
                attachment = remoteStory,
                remoteBytes = null,
                remoteText = "<html>story</html>",
                decodeInlineData = jvmBase64Decode,
            ),
        )
    }

    @Test
    fun previewFallbackAppliesOnlyToImagesWithNonBlankPreview() {
        val posterBase64 = Base64.getEncoder().encodeToString("jpeg-poster".toByteArray())
        val videoWithPoster = AgentAttachment(
            id = "vid-1",
            name = "clip.mp4",
            kind = "document",
            mediaType = "video/mp4",
            byteCount = 4_096,
            preview = posterBase64,
            assetSha256 = "a".repeat(64),
        )
        val storyWithPreview = AgentAttachment(
            id = "story-1",
            name = "weekly.html",
            kind = "document",
            mediaType = "text/html",
            byteCount = 1_024,
            preview = posterBase64,
            assetSha256 = "b".repeat(64),
            presentation = "story",
        )
        val imageWithPreview = AgentAttachment(
            id = "img-1",
            name = "photo.jpg",
            kind = "image",
            mediaType = "image/jpeg",
            byteCount = 2_048,
            preview = posterBase64,
            assetSha256 = "c".repeat(64),
        )
        val imageWithoutPreview = imageWithPreview.copy(preview = "   ")

        assertFalse(hasUsablePreviewFallback(videoWithPoster))
        assertFalse(hasUsablePreviewFallback(storyWithPreview))
        assertTrue(hasUsablePreviewFallback(imageWithPreview))
        assertFalse(hasUsablePreviewFallback(imageWithoutPreview))
    }

    @Test
    fun emptyRemoteFetchIsRejectedAndLocalPreviewOrPayloadMatchesFallbackRules() {
        assertNull(resolveFetchedAttachmentBytes(null))
        assertNull(resolveFetchedAttachmentBytes(ByteArray(0)))
        val payload = "hello".toByteArray()
        assertArrayEquals(payload, resolveFetchedAttachmentBytes(payload))

        val posterBase64 = Base64.getEncoder().encodeToString("jpeg-poster".toByteArray())
        val videoWithPoster = AgentAttachment(
            id = "vid-1",
            name = "clip.mp4",
            kind = "document",
            mediaType = "video/mp4",
            byteCount = 4_096,
            preview = posterBase64,
            assetSha256 = "a".repeat(64),
        )
        assertFalse(hasLocalPreviewOrPayload(videoWithPoster, remoteBytes = null, remoteText = null))
        assertFalse(hasLocalPreviewOrPayload(videoWithPoster, remoteBytes = ByteArray(0), remoteText = "   "))
        assertTrue(hasLocalPreviewOrPayload(videoWithPoster, remoteBytes = payload, remoteText = null))
        assertTrue(hasLocalPreviewOrPayload(videoWithPoster.copy(data = posterBase64), remoteBytes = null, remoteText = null))
        assertFalse(hasLocalPreviewOrPayload(videoWithPoster.copy(data = "  "), remoteBytes = null, remoteText = null))

        val imageWithThumb = videoWithPoster.copy(id = "img-1", name = "photo.jpg", kind = "image", mediaType = "image/jpeg")
        assertTrue(hasLocalPreviewOrPayload(imageWithThumb, remoteBytes = null, remoteText = null))

        val docAttachment = videoWithPoster.copy(id = "doc-1", name = "notes.md", mediaType = "text/markdown", preview = null)
        assertFalse(hasLocalPreviewOrPayload(docAttachment, remoteBytes = null, remoteText = null))
        assertTrue(hasLocalPreviewOrPayload(docAttachment, remoteBytes = null, remoteText = "# Notes"))
    }
}
