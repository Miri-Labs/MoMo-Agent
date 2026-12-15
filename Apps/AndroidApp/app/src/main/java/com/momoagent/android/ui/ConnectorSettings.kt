package com.momoagent.android.ui

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import com.momoagent.android.R
import com.momoagent.android.data.AgentApi
import com.momoagent.android.data.ConnectorsStatusSnapshot
import com.momoagent.android.data.StoredPairing
import java.io.IOException
import java.net.URI
import java.net.URISyntaxException
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

internal fun validAuthorizationUrl(url: String): Boolean = try {
    val uri = URI(url)
    uri.scheme.equals("https", ignoreCase = true) && !uri.host.isNullOrBlank() && uri.rawUserInfo == null
} catch (_: URISyntaxException) {
    false
}

/** Retain the mobile authorization check across browser launches and screen recreation. */
internal class ConnectorSettings(private val app: AppViewModel) : ViewModel() {
    var snapshot by mutableStateOf<ConnectorsStatusSnapshot?>(null)
        private set
    var busy by mutableStateOf(false)
        private set
    var notice by mutableStateOf<Int?>(null)
        private set
    var error by mutableStateOf<Int?>(null)
        private set
    var authorizationUrl by mutableStateOf<String?>(null)
        private set
    private var task: Job? = null

    init {
        viewModelScope.launch {
            snapshotFlow { app.storedPairing?.credential }.drop(1).collect {
                task?.cancel()
                task = null
                snapshot = null
                authorizationUrl = null
                notice = null
                error = null
                busy = false
            }
        }
    }

    private suspend fun <T> request(block: AgentApi.(StoredPairing) -> T): T = withContext(Dispatchers.IO) {
        app.api.block(app.storedPairing ?: throw IOException("Not paired"))
    }

    private fun perform(action: suspend () -> Unit) {
        if (busy || authorizationUrl != null) return
        busy = true
        notice = null
        error = null
        task = viewModelScope.launch(start = CoroutineStart.LAZY) {
            try {
                settingsAction({ error = it; notice = null }, action)
            } finally {
                if (task == coroutineContext[Job]) busy = false
            }
        }
        task?.start()
    }

    private suspend fun refresh() {
        snapshot = request { connectorsStatus(it.connection, it.credential) }
    }

    fun reload() = perform {
        refresh()
        if (snapshot?.connectors?.email?.pending == true) checkAuthorization()
    }

    fun startOAuth(provider: String) = perform {
        val url = request { startEmailConnectorOAuth(it.connection, it.credential, provider) }
        if (validAuthorizationUrl(url)) authorizationUrl = url else error = R.string.link_unavailable
    }

    fun browserOpened(opened: Boolean) {
        authorizationUrl = null
        if (!opened) {
            error = R.string.link_web_failed
            return
        }
        perform {
            notice = R.string.connectors_oauth_opened
            repeat(12) {
                delay(4_000L)
                if (checkAuthorization()) return@perform
            }
            notice = R.string.connectors_pending
            refresh()
        }
    }

    private suspend fun checkAuthorization(): Boolean {
        val check = request { checkEmailConnectorOAuth(it.connection, it.credential) }
        if (check.pending && !check.connected) return false
        notice = if (check.connected) R.string.connectors_connected else null
        if (!check.connected) error = R.string.connectors_not_connected
        refresh()
        return true
    }

    fun sync(connector: String) = perform {
        val failure = request { syncConnector(it.connection, it.credential, connector) }
        if (failure.isNullOrBlank()) notice = R.string.connectors_synced else error = R.string.task_hint_failed
        refresh()
    }

    fun disconnect(connector: String) = perform {
        request { disconnectConnector(it.connection, it.credential, connector) }
        refresh()
    }

    fun updateKey(key: String) = perform {
        request { updateEmailConnectorKey(it.connection, it.credential, key) }
        refresh()
    }
}
