package com.momoagent.android.remote

import android.content.Context
import android.media.MediaRecorder
import android.os.Build
import java.io.File
import java.io.IOException
import java.util.UUID

/**
 * Records 16 kHz mono AAC-LC M4A audio clips (32 kbps, max 120s) matching the
 * Mac `POST /context/v1/speech/dictate` wire format (`PhoneRemoteAgent.swift:1367-1395`).
 */
class VoiceDictationRecorder(private val context: Context) {
    private var recorder: MediaRecorder? = null
    private var outputFile: File? = null
    private var startedAtMs: Long = 0L

    val isRecording: Boolean
        get() = recorder != null

    fun start(onMaxDurationReached: (() -> Unit)? = null) {
        cancel()
        val dir = File(context.cacheDir, "dictation").apply { mkdirs() }
        val file = File(dir, "dictate-${UUID.randomUUID()}.m4a")
        val mediaRecorder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            MediaRecorder(context)
        } else {
            @Suppress("DEPRECATION")
            MediaRecorder()
        }
        try {
            mediaRecorder.apply {
                setAudioSource(MediaRecorder.AudioSource.VOICE_RECOGNITION)
                setOutputFormat(MediaRecorder.OutputFormat.MPEG_4)
                setAudioEncoder(MediaRecorder.AudioEncoder.AAC)
                setAudioChannels(1)
                setAudioSamplingRate(16_000)
                setAudioEncodingBitRate(32_000)
                setMaxDuration(120_000)
                setOnInfoListener { _, what, _ ->
                    if (what == MediaRecorder.MEDIA_RECORDER_INFO_MAX_DURATION_REACHED) {
                        onMaxDurationReached?.invoke()
                    }
                }
                setOutputFile(file.absolutePath)
                prepare()
                start()
            }
            recorder = mediaRecorder
            outputFile = file
            startedAtMs = System.currentTimeMillis()
        } catch (error: Exception) {
            runCatching { mediaRecorder.release() }
            file.delete()
            throw IOException("Failed to start voice recording: ${error.message}", error)
        }
    }

    /** Stops recording and returns the encoded M4A bytes, or null if shorter than 250ms. */
    fun stopAndReadBytes(): ByteArray? {
        val active = recorder ?: return null
        val file = outputFile
        val elapsed = System.currentTimeMillis() - startedAtMs
        recorder = null
        outputFile = null
        return try {
            runCatching { active.stop() }
            runCatching { active.release() }
            if (elapsed < 250L || file == null || !file.exists() || file.length() <= 0L) {
                file?.delete()
                null
            } else {
                val bytes = file.readBytes()
                file.delete()
                bytes
            }
        } finally {
            file?.delete()
        }
    }

    fun cancel() {
        val active = recorder
        val file = outputFile
        recorder = null
        outputFile = null
        if (active != null) {
            runCatching { active.stop() }
            runCatching { active.release() }
        }
        file?.delete()
    }
}
