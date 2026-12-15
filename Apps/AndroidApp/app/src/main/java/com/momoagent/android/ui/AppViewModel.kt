package com.momoagent.android.ui

import android.app.Application
import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.os.Build
import android.os.SystemClock
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.momoagent.android.R
import com.momoagent.android.capture.CaptureController
import com.momoagent.android.capture.CaptureLiveState
import com.momoagent.android.data.AgentApi
import com.momoagent.android.data.AgentAttachment
import com.momoagent.android.data.AgentConnection
import com.momoagent.android.data.AgentHttpException
import com.momoagent.android.data.AudioChunkLedger
import com.momoagent.android.data.ConnectionRoute
import com.momoagent.android.data.ConnectionRouteCatalog
import com.momoagent.android.data.ConnectionRouteRacer
import com.momoagent.android.data.PairingCode
import com.momoagent.android.data.PairingStore
import com.momoagent.android.data.StoredPairing
import com.momoagent.android.remote.AudioPlaybackManager
import com.momoagent.android.remote.AudioUploadCoordinator
import com.momoagent.android.remote.ContextStore
import com.momoagent.android.remote.ConversationStore
import com.momoagent.android.remote.DeviceTelemetrySync
import com.momoagent.android.remote.PairingManager
import com.momoagent.android.remote.TodayStore
import java.io.File
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.json.Json

internal class ForegroundRefresh(private val intervalMs: Long = 60_000L) {
    private var lastRefreshMs: Long? = null

    fun shouldRefresh(nowMs: Long, force: Boolean = false): Boolean {
        val previous = lastRefreshMs
        if (!force && previous != null && nowMs - previous < intervalMs) return false
        lastRefreshMs = nowMs
        return true
    }
}

enum class SetupStep { Welcome, Connect, Completed, Deferred }

class AppViewModel(application: Application) : AndroidViewModel(application) {
    val api = AgentApi()
    private val store = PairingStore(application)
    private val ledger = AudioChunkLedger.getInstance(application)
    private val json = Json { ignoreUnknownKeys = true }
    val pairing = PairingManager(api, store, viewModelScope)

    val captureState: StateFlow<CaptureLiveState> = CaptureController.state

    var setup by mutableStateOf(SetupStep.Welcome)
        private set
    var storedPairing by mutableStateOf<StoredPairing?>(null)
        private set
    var conversationStore by mutableStateOf<ConversationStore?>(null)
        private set
    var todayStore by mutableStateOf<TodayStore?>(null)
        private set
    var contextStore by mutableStateOf<ContextStore?>(null)
        private set
    var audioPlayback by mutableStateOf<AudioPlaybackManager?>(null)
        private set
    var audioUploadCoordinator by mutableStateOf<AudioUploadCoordinator?>(null)
        private set
    var deviceTelemetry by mutableStateOf<DeviceTelemetrySync?>(null)
        private set
    var dayStartHour by mutableIntStateOf(store.loadDayStartHour())
        private set
    var manualFailure by mutableStateOf<String?>(null)
        private set
    var manualConnecting by mutableStateOf(false)
        private set
    var manualSuccess by mutableIntStateOf(0)
        private set
    var unpairFailed by mutableStateOf(false)
        private set
    var probingRoutes by mutableStateOf(false)
        private set
    var routeProbeMessage by mutableStateOf<String?>(null)
        private set

    private var sessionRoot = SupervisorJob(viewModelScope.coroutineContext[Job])
    private var sessionScope: CoroutineScope? = null
    private var removing = false
    private var localWipePending = false
    private var contextRefresh = ForegroundRefresh()
    private var routeCatalog: ConnectionRouteCatalog? = null
    private var promotionJob: Job? = null
    private var networkCallbackRegistered = false
    private val connectivityManager =
        application.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
    private val networkCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            onNetworkChanged()
        }

        override fun onLost(network: Network) {
            routeCatalog?.resetSilentBackoff()
        }
    }

    init {
        registerNetworkMonitor()
        pairing.onConnected = { saved ->
            storedPairing = saved
            createStores(saved)
        }
        val saved = store.load()
        if (saved != null) {
            storedPairing = saved
            setup = SetupStep.Completed
            createStores(saved)
        } else {
            setup = when (store.loadSetupStep()) {
                "connect" -> SetupStep.Connect
                "deferred" -> SetupStep.Deferred
                else -> SetupStep.Welcome
            }
        }
    }

    private var foreground = false

    fun onStart() {
        foreground = true
        if (removing || localWipePending) return
        if (storedPairing != null) {
            startSession()
        } else if (setup == SetupStep.Connect) {
            pairing.resume(deviceName())
        }
    }

    private fun startSession() {
        conversationStore?.start()
        todayStore?.refresh(force = false)
        todayStore?.flushOutboxAsync()
        if (contextRefresh.shouldRefresh(SystemClock.elapsedRealtime())) contextStore?.loadAll()
        audioUploadCoordinator?.start()
        deviceTelemetry?.syncIfDue()
        startBetterRoutePromotionLoop()
    }

    fun onStop() {
        foreground = false
        promotionJob?.cancel()
        promotionJob = null
        conversationStore?.stop()
        audioPlayback?.stop()
        if (pairing.state.value.stage != com.momoagent.android.remote.PairingStage.Approved) {
            pairing.cancel()
        }
    }

    override fun onCleared() {
        super.onCleared()
        promotionJob?.cancel()
        audioUploadCoordinator?.stop()
        CaptureController.onChunkSealed = null
        unregisterNetworkMonitor()
        audioPlayback?.stop()
        api.closeTransports()
    }

    fun updateDayStartHour(hour: Int) {
        if (removing || localWipePending) return
        val clamped = hour.coerceIn(0, 23)
        dayStartHour = clamped
        store.saveDayStartHour(clamped)
    }

    data class LocalStorageStats(
        val recordingsBytes: Long,
        val cacheBytes: Long,
        val ledgerBytes: Long,
        val freeDeviceBytes: Long,
    ) {
        val totalAppBytes: Long get() = recordingsBytes + cacheBytes + ledgerBytes
    }

    fun computeLocalStorageStats(): LocalStorageStats {
        val app = getApplication<Application>()
        val recDir = File(app.filesDir, "recordings")
        val recBytes = directorySize(recDir)
        val cacheBytes = directorySize(app.cacheDir)
        val dbFile = app.getDatabasePath("momo_audio_ledger.sqlite")
        val dbBytes = (if (dbFile.exists()) dbFile.length() else 0L) +
            File(dbFile.path + "-wal").let { if (it.exists()) it.length() else 0L }
        val freeBytes = runCatching { android.os.StatFs(app.filesDir.absolutePath).availableBytes }.getOrDefault(0L)
        return LocalStorageStats(recBytes, cacheBytes, dbBytes, freeBytes)
    }

    private fun directorySize(dir: File): Long {
        if (!dir.exists()) return 0L
        if (dir.isFile) return dir.length()
        return dir.walkTopDown().filter { it.isFile }.sumOf { it.length() }
    }

    fun startCapture() {
        if (removing || localWipePending) return
        CaptureController.start(getApplication())
        audioUploadCoordinator?.start()
    }

    fun stopCapture() {
        CaptureController.stop(getApplication())
        audioUploadCoordinator?.wake(resetBackoff = false)
    }

    fun retryAudioUploads() {
        if (removing || localWipePending) return
        audioUploadCoordinator?.start()
        audioUploadCoordinator?.wake(resetBackoff = true)
    }

    fun advance(step: SetupStep) {
        if (removing || localWipePending) return
        setup = step
        store.saveSetupStep(
            when (step) {
                SetupStep.Welcome -> "welcome"
                SetupStep.Connect -> "connect"
                SetupStep.Completed -> "completed"
                SetupStep.Deferred -> "deferred"
            },
        )
    }

    fun finishPairing() = advance(SetupStep.Completed)

    fun deferPairing() {
        pairing.clear()
        advance(SetupStep.Deferred)
    }

    fun scan(payload: String) {
        if (removing || localWipePending || manualConnecting) return
        pairing.scan(payload, deviceName())
    }

    fun retryPairing() {
        if (removing || localWipePending || manualConnecting) return
        pairing.resume(deviceName())
    }

    fun clearPairing() {
        pairing.clear()
    }

    fun reconnect() {
        routeCatalog?.resetSilentBackoff()
        refreshAll()
    }

    fun probeBestRoute() {
        if (probingRoutes || removing || localWipePending) return
        val scope = sessionScope ?: return
        val current = storedPairing ?: return
        val catalog = ensureRouteCatalog(current.connection) ?: return
        probingRoutes = true
        routeProbeMessage = null
        scope.launch {
            try {
                catalog.resetSilentBackoff()
                val candidates = catalog.routes
                val result = ConnectionRouteRacer.race(
                    candidates = candidates,
                    headStartMs = 500L,
                ) { candidate ->
                    probeRoute(candidate, current, catalog)
                }
                result.silentIDs.forEach { catalog.markSilent(it) }
                result.answeredIDs.forEach { catalog.markResponsive(it) }
                val winner = result.winner
                if (winner != null) {
                    val switched = winner.id != catalog.primary.id
                    catalog.promote(winner)
                    val updated = winner.toConnection(current.connection, catalog.alternates())
                    if (switched || updated != current.connection) {
                        if (!applyPromotedConnection(updated)) return@launch
                    }
                    val app = getApplication<Application>()
                    routeProbeMessage = if (switched) {
                        app.getString(R.string.settings_probe_switched, winner.kind.name, winner.baseURL)
                    } else {
                        app.getString(R.string.settings_probe_optimal, winner.kind.name)
                    }
                } else {
                    routeProbeMessage = getApplication<Application>().getString(R.string.settings_probe_none)
                }
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                routeProbeMessage = getApplication<Application>().getString(R.string.settings_probe_failed)
            } finally {
                probingRoutes = false
            }
        }
    }

    fun send() {
        conversationStore?.send()
    }

    fun setDraft(value: String) {
        conversationStore?.setDraft(value)
    }

    fun addAttachment(value: AgentAttachment) {
        conversationStore?.addAttachment(value)
    }

    fun removeAttachment(id: String) {
        conversationStore?.removeAttachment(id)
    }

    fun retry(operationID: String) {
        conversationStore?.retry(operationID)
    }

    fun dismissChatFailure() {
        conversationStore?.dismissFailure()
    }

    fun dismissProviderNotice() {
        conversationStore?.dismissProviderNotice()
    }

    fun saveReadingPosition(value: String?) {
        conversationStore?.saveReadingPosition(value)
    }

    fun refreshAll() {
        if (removing || localWipePending) return
        conversationStore?.refresh()
        todayStore?.refresh(force = true)
        todayStore?.flushOutboxAsync()
        contextRefresh.shouldRefresh(SystemClock.elapsedRealtime(), force = true)
        contextStore?.loadAll()
        audioUploadCoordinator?.wake(resetBackoff = true)
    }

    fun unpair() = removePairing(forceLocal = false)

    fun forceUnpair() = removePairing(forceLocal = true)

    private fun removePairing(forceLocal: Boolean) {
        if (removing || manualConnecting) return
        removing = true
        unpairFailed = false
        pairing.cancel()
        viewModelScope.launch {
            try {
                val saved = storedPairing
                if (!forceLocal && !localWipePending && saved != null) {
                    // An unsupported endpoint (including 404) does not revoke the bearer token.
                    withContext(Dispatchers.IO) { api.revoke(saved.connection, saved.credential) }
                }
                localWipePending = true
                withContext(NonCancellable) { clearLocal() }
                localWipePending = false
            } catch (error: CancellationException) {
                throw error
            } catch (_: Exception) {
                unpairFailed = true
            } finally {
                removing = false
            }
        }
    }

    private suspend fun clearLocal() {
        val app = getApplication<Application>()
        CaptureController.onChunkSealed = null
        sessionScope = null
        sessionRoot.cancel()
        audioUploadCoordinator?.stop()
        conversationStore?.stop()
        audioPlayback?.stop()
        CaptureController.stopAndAwait(app)
        sessionRoot.join()
        api.closeTransports()
        clearBrowserData(app)
        withContext(Dispatchers.IO) {
            wipePairingFiles(app.filesDir, app.cacheDir)
            ledger.clearAll()
            store.clear()
        }
        sessionRoot = SupervisorJob(viewModelScope.coroutineContext[Job])
        promotionJob = null
        routeCatalog = null
        routeProbeMessage = null
        manualFailure = null
        dayStartHour = store.loadDayStartHour()
        audioUploadCoordinator = null
        deviceTelemetry = null
        conversationStore = null
        todayStore = null
        contextStore = null
        audioPlayback = null
        storedPairing = null
        setup = SetupStep.Connect
        store.saveSetupStep("connect")
    }

    fun manualConnect(configuration: String, credential: String) {
        if (manualConnecting || removing || localWipePending) return
        pairing.cancel()
        manualFailure = null
        manualConnecting = true
        viewModelScope.launch {
            try {
                val connection = json.decodeFromString<AgentConnection>(configuration.trim())
                val key = credential.trim()
                if (key.isEmpty()) throw IllegalArgumentException("credential required")
                if (!PairingCode.isAllowedBaseURL(connection.baseURL, connection.network) ||
                    !PairingCode.isAllowedBaseURL(connection.dataURL, connection.network)
                ) {
                    throw IllegalArgumentException("connection address is not allowed")
                }
                withContext(Dispatchers.IO) {
                    val capabilities = api.capabilities(connection, key)
                    if (capabilities.features.runSubmission != true ||
                        capabilities.features.runsIdempotency?.durable != true
                    ) {
                        throw IllegalArgumentException("Mac Agent does not support durable runs")
                    }
                    val status = api.contextStatus(connection, key)
                    if (status.workspaceID != connection.workspaceID || !status.sourceSync) {
                        throw IllegalArgumentException("Mac context identity mismatch")
                    }
                }
                check(store.save(connection, key)) { "Pairing persistence failed" }
                store.clearPending()
                store.saveSetupStep("completed")
                storedPairing = StoredPairing(connection, key)
                setup = SetupStep.Completed
                createStores(storedPairing!!)
                manualSuccess += 1
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                val message = when {
                    error is AgentHttpException && error.status in setOf(401, 403) -> R.string.connect_rejected
                    error is IllegalArgumentException -> R.string.connect_invalid_code
                    else -> R.string.connect_unavailable
                }
                manualFailure = getApplication<Application>().getString(message)
            } finally {
                manualConnecting = false
            }
        }
    }

    private fun createStores(saved: StoredPairing) {
        sessionScope?.cancel()
        val scope = CoroutineScope(viewModelScope.coroutineContext + SupervisorJob(sessionRoot))
        sessionScope = scope
        contextRefresh = ForegroundRefresh()
        promotionJob?.cancel()
        audioUploadCoordinator?.stop()
        conversationStore?.stop()
        audioPlayback?.stop()
        routeCatalog = saved.connection.primaryRoute()?.let { primary ->
            ConnectionRouteCatalog(primary, saved.connection.alternateRoutes.orEmpty())
        }

        val cacheDir = getApplication<Application>().cacheDir
        val todayCache = File(cacheDir, "today-cache-${saved.connection.assistantID}.json")
        val contextCache = File(cacheDir, "context-cache-${saved.connection.assistantID}.json")

        val ctxStore = ContextStore(
            api = api,
            scope = scope,
            connection = saved.connection,
            credential = saved.credential,
            cacheFile = contextCache,
        )
        val tdStore = TodayStore(
            api = api,
            scope = scope,
            connectionProvider = { storedPairing?.connection ?: saved.connection },
            credential = saved.credential,
            cacheFile = todayCache,
        )
        val player = AudioPlaybackManager(
            context = getApplication(),
            api = api,
            scope = scope,
            connectionProvider = { storedPairing?.connection ?: saved.connection },
            credential = saved.credential,
        )
        val uploader = AudioUploadCoordinator(
            api = api,
            ledger = ledger,
            scope = scope,
            connectionProvider = { storedPairing?.connection ?: saved.connection },
            credential = saved.credential,
            onTranscriptsSettled = { ctxStore.loadSources() },
        )
        val telemetry = DeviceTelemetrySync(
            context = getApplication(),
            api = api,
            scope = scope,
            connectionProvider = { storedPairing?.connection ?: saved.connection },
            credential = saved.credential,
            deviceID = store.deviceID(),
            initialEnabled = store.loadDeviceTelemetryEnabled(),
            onPersistEnabled = { if (scope.isActive) store.saveDeviceTelemetryEnabled(it) },
        )
        CaptureController.onChunkSealed = { uploader.wake(resetBackoff = false) }

        val convStore = ConversationStore(
            api = api,
            scope = scope,
            connection = saved.connection,
            credential = saved.credential,
            pendingSends = { store.pendingSends(storedPairing?.connection ?: saved.connection) },
            checkpointSend = { id, payload -> store.checkpointSend(storedPairing?.connection ?: saved.connection, id, payload) },
            loadReadingPosition = { store.loadReadingPosition(saved.connection.assistantID) },
            saveReadingPosition = { value -> store.saveReadingPosition(saved.connection.assistantID, value) },
            onDomainInvalidation = { resource ->
                when (resource) {
                    "today" -> tdStore.refresh(force = true)
                    "memories" -> ctxStore.loadMemories()
                    "transcripts", "summaries", "voiceprints" -> ctxStore.loadSources()
                    "illustrations" -> ctxStore.loadIllustrations()
                }
            },
            onConnectionUpdated = { updated ->
                val current = storedPairing
                if (scope.isActive && current != null && current.connection != updated && store.save(updated, current.credential)) {
                    storedPairing = current.copy(connection = updated)
                    ctxStore.updateConnection(updated)
                    syncCatalogWith(updated)
                    tdStore.flushOutboxAsync()
                    uploader.wake(resetBackoff = false)
                }
            },
            onFailoverRequested = { attemptRouteFailover() },
        )
        contextStore = ctxStore
        todayStore = tdStore
        audioPlayback = player
        audioUploadCoordinator = uploader
        deviceTelemetry = telemetry
        conversationStore = convStore
        if (foreground) startSession()
    }

    private fun startBetterRoutePromotionLoop() {
        promotionJob?.cancel()
        promotionJob = sessionScope?.launch {
            while (isActive) {
                delay(BETTER_ROUTE_INTERVAL_MS)
                attemptBetterRoutePromotion()
            }
        }
    }

    private suspend fun attemptBetterRoutePromotion() {
        val current = storedPairing ?: return
        val catalog = ensureRouteCatalog(current.connection) ?: return
        val better = catalog.eligibleBetterRoutes()
        if (better.isEmpty()) return
        val result = ConnectionRouteRacer.race(
            candidates = better,
            headStartMs = 500L,
        ) { candidate ->
            probeRoute(candidate, current, catalog)
        }
        result.silentIDs.forEach { catalog.markBetterRouteFailed(it) }
        val winner = result.winner ?: return
        catalog.promote(winner)
        val updated = winner.toConnection(current.connection, catalog.alternates())
        applyPromotedConnection(updated)
    }

    private suspend fun attemptRouteFailover(): AgentConnection? {
        val current = storedPairing ?: return null
        val catalog = ensureRouteCatalog(current.connection) ?: return null
        val primaryID = catalog.primary.id
        var candidates = catalog.eligibleFailoverRoutes(excludingID = primaryID, includeSilent = false)
        if (candidates.isEmpty()) {
            candidates = catalog.eligibleFailoverRoutes(excludingID = primaryID, includeSilent = true)
        }
        if (candidates.isEmpty()) return null
        val result = ConnectionRouteRacer.race(
            candidates = candidates,
            headStartMs = 500L,
        ) { candidate ->
            probeRoute(candidate, current, catalog)
        }
        result.silentIDs.forEach { catalog.markSilent(it) }
        result.answeredIDs.forEach { catalog.markResponsive(it) }
        val winner = result.winner ?: return null
        catalog.promote(winner)
        return winner.toConnection(current.connection, catalog.alternates())
    }

    private suspend fun probeRoute(
        candidate: ConnectionRoute,
        current: StoredPairing,
        catalog: ConnectionRouteCatalog,
    ): Boolean = withContext(Dispatchers.IO) {
        runCatching {
            val id = api.pairIdentity(candidate)
            if (id.application != "MoMoAgent" || !id.instanceID.equals(current.connection.instanceID, ignoreCase = true)) {
                return@runCatching false
            }
            val probeConn = candidate.toConnection(current.connection, catalog.alternates())
            val caps = api.capabilities(probeConn, current.credential, timeoutMs = 5_000L)
            caps.features.runSubmission == true
        }.getOrDefault(false)
    }

    private fun applyPromotedConnection(updated: AgentConnection): Boolean {
        val current = storedPairing ?: return false
        if (!store.save(updated, current.credential)) {
            routeProbeMessage = getApplication<Application>().getString(R.string.settings_probe_failed)
            return false
        }
        storedPairing = current.copy(connection = updated)
        contextStore?.updateConnection(updated)
        conversationStore?.updateConnection(updated)
        todayStore?.flushOutboxAsync()
        audioUploadCoordinator?.wake(resetBackoff = false)
        return true
    }

    private fun ensureRouteCatalog(connection: AgentConnection): ConnectionRouteCatalog? {
        val existing = routeCatalog
        if (existing != null) {
            syncCatalogWith(connection)
            return existing
        }
        val primary = connection.primaryRoute() ?: return null
        return ConnectionRouteCatalog(primary, connection.alternateRoutes.orEmpty()).also {
            routeCatalog = it
        }
    }

    private fun syncCatalogWith(connection: AgentConnection) {
        val primary = connection.primaryRoute() ?: return
        val existing = routeCatalog
        if (existing == null) {
            routeCatalog = ConnectionRouteCatalog(primary, connection.alternateRoutes.orEmpty())
            return
        }
        if (existing.primary.id != primary.id) {
            existing.promote(primary)
        }
        val reported = connection.alternateRoutes.orEmpty().map {
            com.momoagent.android.data.ReportedDirectEndpoint(
                baseURL = it.baseURL,
                dataURL = it.dataURL,
                network = it.network,
                relayCode = it.relayCode,
                tlsSHA256 = it.tlsSHA256,
            )
        }
        if (reported.isNotEmpty()) {
            existing.learn(reported, backupRelayEnabled = null)
        }
    }

    private fun onNetworkChanged() {
        viewModelScope.launch {
            if (removing || localWipePending) return@launch
            sessionScope?.launch {
                routeCatalog?.resetSilentBackoff()
                todayStore?.flushOutbox()
                audioUploadCoordinator?.wake(resetBackoff = false)
                attemptBetterRoutePromotion()
            }
        }
    }

    private fun registerNetworkMonitor() {
        val cm = connectivityManager ?: return
        runCatching {
            cm.registerDefaultNetworkCallback(networkCallback)
            networkCallbackRegistered = true
        }
    }

    private fun unregisterNetworkMonitor() {
        if (!networkCallbackRegistered) return
        runCatching {
            connectivityManager?.unregisterNetworkCallback(networkCallback)
        }
        networkCallbackRegistered = false
    }

    private fun deviceName(): String {
        val manufacturer = Build.MANUFACTURER.orEmpty().trim()
        val model = Build.MODEL.orEmpty().trim()
        return listOf(manufacturer, model).filter { it.isNotEmpty() }.joinToString(" ").ifEmpty { "Android" }
    }

    companion object {
        private const val BETTER_ROUTE_INTERVAL_MS = 60_000L
    }
}
