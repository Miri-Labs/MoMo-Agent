package com.momoagent.android.remote

import com.momoagent.android.data.AgentHttpException
import com.momoagent.android.data.DesktopVideoSignal
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Test

class DesktopProtocolTest {
    @Test
    fun onlyAcceptsAnswerForCurrentOffer() {
        val offer = DesktopVideoSignal(1, "current", "offer")
        val answer = offer.copy(sdp = "answer")
        assertEquals("answer", answer.validatedAnswerSdp(offer))
        assertThrows(IllegalArgumentException::class.java) { answer.copy(version = 2).validatedAnswerSdp(offer) }
        assertThrows(IllegalArgumentException::class.java) { answer.copy(nonce = "old").validatedAnswerSdp(offer) }
    }

    @Test
    fun chunksAtUtf16BoundaryWithoutSplittingSupplementaryCharacters() {
        val prefix = "a".repeat(1023)
        val suffix = "\uD842\uDFB7" + "b".repeat(1022)
        val events = desktopTextEvents("$prefix$suffix\r\n\rc\n").toList()
        assertEquals(listOf(prefix, suffix, null, null, "c", null), events.map { it.text })
        assertEquals(listOf("return", "return", "return"), events.mapNotNull { it.key })
    }

    @Test
    fun shortcutsUseMacPhysicalKeysAndDoNotDuplicateShift() {
        for ((symbol, key) in mapOf("!" to "1", "@" to "2", "?" to "/", "|" to "\\", "\"" to "'")) {
            val event = desktopShortcut(symbol, setOf("shift", "command"))
            assertEquals(key, event?.key)
            assertEquals(listOf("command", "shift"), event?.modifiers)
        }
        assertEquals(listOf("control", "shift"), desktopShortcut("!", setOf("control"))?.modifiers)
        assertNull(desktopShortcut("?", emptySet()))
        assertNull(desktopShortcut("\n", setOf("shift")))
    }

    @Test
    fun benignForbiddenDoesNotRevokePairing() {
        assertEquals(DesktopFailure.Permissions, classifyDesktopFailure(AgentHttpException(403, "input denied")))
        assertEquals(DesktopFailure.Revoked, classifyDesktopFailure(AgentHttpException(403, "device_revoked")))
        assertEquals(DesktopFailure.Revoked, classifyDesktopFailure(AgentHttpException(401, "unauthorized")))
    }

    @Test
    fun codecPreferenceKeepsRepairCodecsAndFallbacks() {
        val repair = listOf("video/rtx", "video/red", "video/ulpfec")
        val codecs = repair + listOf("video/H264", "video/H265", "video/VP8")
        assertEquals(listOf("video/H265", "video/H264") + repair + "video/VP8",
            codecs.sortedBy { desktopCodecPriority(it, null) })
        assertEquals(1, desktopCodecPriority("video/h264", "64001f"))
    }
}
