package com.momoagent.android.ui

import com.momoagent.android.R
import com.momoagent.android.data.AgentHttpException
import com.momoagent.android.data.MacSpeechSettings
import java.io.IOException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** Screen-scoped requests; only presentation callbacks run on the main thread. */
internal class SettingsRequests(private val app: AppViewModel, private val scope: CoroutineScope) {
    private val api = app.api
    private val pair get() = app.storedPairing ?: throw IOException("Not paired")

    fun launch(onError: (Int) -> Unit, action: suspend SettingsRequests.() -> Unit) {
        scope.launch { settingsAction(onError) { action() } }
    }

    suspend fun speech() = withContext(Dispatchers.IO) {
        val saved = pair
        api.transcriptionStatus(saved.connection, saved.credential)
    }

    suspend fun save(settings: MacSpeechSettings) = withContext(Dispatchers.IO) {
        val saved = pair
        api.updateSpeechSettings(saved.connection, saved.credential, settings)
    }

    suspend fun storage() = withContext(Dispatchers.IO) { app.computeLocalStorageStats() }

    suspend fun profiles() = withContext(Dispatchers.IO) {
        val saved = pair
        api.voiceprintProfiles(saved.connection, saved.credential)
    }

    suspend fun create(name: String, owner: Boolean) = withContext(Dispatchers.IO) {
        val saved = pair
        api.createVoiceprintProfile(saved.connection, saved.credential, name, owner)
    }

    suspend fun deleteProfile(id: String) = withContext(Dispatchers.IO) {
        val saved = pair
        api.deleteVoiceprintProfile(saved.connection, saved.credential, id)
    }

    suspend fun deleteSample(id: String, sample: String) = withContext(Dispatchers.IO) {
        val saved = pair
        api.deleteVoiceprintSample(saved.connection, saved.credential, id, sample)
    }

    suspend fun sampleAudio(id: String, sample: String) = withContext(Dispatchers.IO) {
        val saved = pair
        api.downloadVoiceprintSampleAudio(saved.connection, saved.credential, id, sample)
    }

    suspend fun rematch(): Int {
        val summary = withContext(Dispatchers.IO) {
            val saved = pair
            api.rematchVoiceprints(saved.connection, saved.credential)
        }
        app.contextStore?.loadSources()
        return summary.updatedSpans
    }

    suspend fun enroll(id: String, bytes: ByteArray) = withContext(Dispatchers.IO) {
        val saved = pair
        api.enrollVoiceprintSample(saved.connection, saved.credential, id, bytes).profile
    }
}

internal suspend fun settingsAction(onError: (Int) -> Unit, action: suspend () -> Unit) {
    try {
        action()
    } catch (error: AgentHttpException) {
        onError(if (error.status == 401) R.string.desktop_pairing_lost else R.string.task_hint_failed)
    } catch (_: IOException) {
        onError(R.string.connect_unavailable)
    } catch (_: IllegalArgumentException) {
        onError(R.string.task_hint_failed)
    } catch (_: SecurityException) {
        onError(R.string.task_hint_failed)
    }
}
