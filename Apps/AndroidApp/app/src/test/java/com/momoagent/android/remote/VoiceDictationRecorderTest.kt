package com.momoagent.android.remote

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class VoiceDictationRecorderTest {
    @Test
    fun onlyRecoverFinalizedAudioAfterDurationLimit() {
        assertTrue(usableVoiceClip(false, true, 120_000) { 119_963 })
        assertFalse(usableVoiceClip(false, true, 120_000) { null })
        assertFalse(usableVoiceClip(false, true, 120_000) { 120 })
        assertFalse(usableVoiceClip(false, false, 120_000) { error("Not an automatic stop") })
    }

    @Test
    fun normalStopsAndShortClipsDoNotProbeMetadata() {
        assertTrue(usableVoiceClip(true, false, 250) { error("Already stopped") })
        assertFalse(usableVoiceClip(true, false, 249) { error("Too short") })
        assertFalse(usableVoiceClip(false, true, 0) { error("Not started") })
    }
}
