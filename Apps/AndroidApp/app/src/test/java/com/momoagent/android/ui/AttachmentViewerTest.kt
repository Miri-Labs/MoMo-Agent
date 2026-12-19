package com.momoagent.android.ui

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class AttachmentViewerTest {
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
}
