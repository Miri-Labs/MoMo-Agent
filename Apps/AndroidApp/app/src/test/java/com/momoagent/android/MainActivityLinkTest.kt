package com.momoagent.android

import android.content.Intent
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class MainActivityLinkTest {
    @Test
    fun onlyAcceptsValidatedInternalViewIntents() {
        val id = "11111111-1111-1111-1111-111111111111"
        val source = "momoagent://source/$id/$id?version=1&generation=0"
        val memory = "momoagent://memory/notes/hello%20world.md"
        assertEquals(source, internalLink(Intent.ACTION_VIEW, source))
        assertEquals(memory, internalLink(Intent.ACTION_VIEW, memory))
        assertNull(internalLink(Intent.ACTION_MAIN, memory))
        assertNull(internalLink(Intent.ACTION_VIEW, null))
        assertNull(internalLink(Intent.ACTION_VIEW, "https://example.org"))
        assertNull(internalLink(Intent.ACTION_VIEW, "momoagent://memory/%2e%2e/private"))
        assertNull(internalLink(Intent.ACTION_VIEW, "$source&generation=3"))
        assertNull(internalLink(Intent.ACTION_VIEW, "momoagent://unknown/path"))
    }
}
