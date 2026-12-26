package com.momoagent.android.data

import java.net.URI
import kotlin.math.min
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancelChildren
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.serialization.Serializable

enum class ConnectionRouteKind(val priority: Int) {
    Loopback(0),
    Lan(1),
    Tailnet(2),
    DirectHttps(3),
    Relay(4),
}

@Serializable
data class ConnectionRoute(
    val id: String,
    val baseURL: String,
    val dataURL: String,
    val network: String? = null,
    val relayCode: String? = null,
    val tlsSHA256: String? = null,
) {
    val kind: ConnectionRouteKind
        get() = classifyRoute(baseURL, network)

    fun toConnection(template: AgentConnection, alternates: List<ConnectionRoute>?): AgentConnection =
        template.copy(
            baseURL = baseURL,
            dataURL = dataURL,
            network = network,
            relayCode = relayCode,
            tlsSHA256 = tlsSHA256,
            alternateRoutes = alternates?.takeIf { it.isNotEmpty() },
        )

    companion object {
        fun from(
            baseURL: String,
            dataURL: String? = null,
            network: String? = null,
            relayCode: String? = null,
            tlsSHA256: String? = null,
        ): ConnectionRoute? {
            val trimmedBase = baseURL.trim().trimEnd('/')
            val uri = runCatching { URI(trimmedBase) }.getOrNull() ?: return null
            val scheme = uri.scheme?.lowercase() ?: return null
            val host = uri.host?.lowercase()?.takeIf { it.isNotBlank() } ?: return null
            val kind = classifyRoute(trimmedBase, network)
            if (!keepsItsHost(scheme, host, uri.port, kind, network, relayCode, tlsSHA256)) return null
            val portPart = if (uri.port == -1 || uri.port == okhttp3.HttpUrl.defaultPort(scheme)) "" else ":${uri.port}"
            val canonicalID = "${kind.name.lowercase()}:$scheme://$host$portPart"
            val resolvedData = dataURL?.trim()?.trimEnd('/')?.takeIf { it.isNotEmpty() }
                ?: "$trimmedBase/context"
            if (!sameContextOrigin(uri, resolvedData)) return null
            return ConnectionRoute(
                id = canonicalID,
                baseURL = trimmedBase,
                dataURL = resolvedData,
                network = network,
                relayCode = relayCode,
                tlsSHA256 = tlsSHA256,
            )
        }

        private fun URI.effectivePort(): Int = if (port == -1) okhttp3.HttpUrl.defaultPort(scheme.lowercase()) else port

        internal fun sameContextOrigin(baseURL: String, dataURL: String): Boolean {
            val base = runCatching { URI(baseURL.trim().trimEnd('/')) }.getOrNull() ?: return false
            return sameContextOrigin(base, dataURL.trim().trimEnd('/'))
        }

        // Both endpoints receive credentials. Compare raw paths to reject encoded separators.
        private fun sameContextOrigin(base: URI, dataURL: String): Boolean {
            val data = runCatching { URI(dataURL) }.getOrNull() ?: return false
            return base.scheme?.lowercase() in setOf("http", "https") && base.host != null &&
                base.rawUserInfo == null && base.rawQuery == null && base.rawFragment == null && base.rawPath == "" &&
                data.rawUserInfo == null && data.rawQuery == null && data.rawFragment == null &&
                base.scheme.equals(data.scheme, ignoreCase = true) && base.host.equals(data.host, ignoreCase = true) &&
                base.effectivePort() in 1..65535 && base.effectivePort() == data.effectivePort() &&
                (data.rawPath == "" || data.rawPath == "/context")
        }

        fun classifyRoute(baseURL: String, network: String?): ConnectionRouteKind {
            val uri = runCatching { URI(baseURL.trim()) }.getOrNull()
            val host = uri?.host?.lowercase().orEmpty()
            return when {
                network == "relay" -> ConnectionRouteKind.Relay
                network == "tailscale" || PairingCode.isTailnetHost(host) || host.endsWith(".ts.net") ->
                    ConnectionRouteKind.Tailnet
                PairingCode.isLoopback(host) -> ConnectionRouteKind.Loopback
                network == "lan" || host.endsWith(".local") || PairingCode.isPrivateIPv4(host) ->
                    ConnectionRouteKind.Lan
                else -> ConnectionRouteKind.DirectHttps
            }
        }

        private fun keepsItsHost(
            scheme: String,
            host: String,
            port: Int,
            kind: ConnectionRouteKind,
            network: String?,
            relayCode: String?,
            tlsSHA256: String?,
        ): Boolean = when (kind) {
            ConnectionRouteKind.Relay ->
                (scheme == "https" || (scheme == "http" && PairingCode.isLoopback(host))) &&
                    RelayCipher.isValidRelayCode(relayCode)
            ConnectionRouteKind.Tailnet ->
                scheme == "https" || (scheme == "http" && network == "tailscale" &&
                    PairingCode.isTailnetHost(host) && port == 8767)
            ConnectionRouteKind.Lan ->
                scheme == "https" && (network != "lan" || tlsSHA256?.matches(Regex("[0-9a-f]{64}")) == true)
            ConnectionRouteKind.Loopback -> scheme == "http" || scheme == "https"
            ConnectionRouteKind.DirectHttps -> scheme == "https"
        }
    }
}

/**
 * Multi-route catalog matching `ConnectionRoutes.swift`: learns endpoints from Mac
 * `/v1/capabilities` (`momo_connection.direct_endpoints`), ranks by preference, and
 * tracks exponential silent backoff per route.
 */
class ConnectionRouteCatalog(
    primary: ConnectionRoute,
    alternates: List<ConnectionRoute> = emptyList(),
) {
    private val lock = Any()
    private val entries = LinkedHashMap<String, ConnectionRoute>()
    private val silentUntil = mutableMapOf<String, Long>()
    private val silentFailures = mutableMapOf<String, Int>()
    private val betterRouteCooldownUntil = mutableMapOf<String, Long>()
    private var primaryID: String = primary.id

    init {
        syncSnapshot(primary, alternates)
    }

    // Persisted alternates are a full snapshot, unlike incremental capability advertisements.
    internal fun syncSnapshot(primary: ConnectionRoute, alternates: List<ConnectionRoute>) = synchronized(lock) {
        val next = linkedMapOf(primary.id to primary)
        for (route in alternates) {
            val valid = ConnectionRoute.from(route.baseURL, route.dataURL, route.network, route.relayCode, route.tlsSHA256)
                ?: continue
            next.putIfAbsent(valid.id, valid)
        }
        entries.clear()
        entries.putAll(next)
        primaryID = primary.id
        silentUntil.keys.retainAll(next.keys)
        silentFailures.keys.retainAll(next.keys)
        betterRouteCooldownUntil.keys.retainAll(next.keys)
        Unit
    }

    val primary: ConnectionRoute
        get() = synchronized(lock) { entries[primaryID] ?: entries.values.first() }

    val routes: List<ConnectionRoute>
        get() = synchronized(lock) {
            entries.values.sortedWith(compareBy<ConnectionRoute> { it.kind.priority }.thenBy { it.id })
        }

    fun alternates(limit: Int = MAX_PERSISTED_ALTERNATES): List<ConnectionRoute> =
        synchronized(lock) {
            entries.values
                .sortedWith(compareBy<ConnectionRoute> { it.kind.priority }.thenBy { it.id })
                .filterNot { it.id == primaryID }
                .take(limit)
        }

    fun learn(
        reported: List<ReportedDirectEndpoint>,
        backupRelayEnabled: Boolean?,
    ): Boolean = synchronized(lock) {
        val learned = reported.mapNotNull { endpoint ->
            ConnectionRoute.from(
                baseURL = endpoint.baseURL,
                dataURL = endpoint.dataURL,
                network = endpoint.network,
                relayCode = endpoint.relayCode,
                tlsSHA256 = endpoint.tlsSHA256,
            )
        }
        val before = entries.values.toList()
        val learnedIDs = learned.map { it.id }.toSet()
        val learnedKinds = learned.map { it.kind }.toSet()

        val iterator = entries.entries.iterator()
        while (iterator.hasNext()) {
            val (id, route) = iterator.next()
            if (id == primaryID || id in learnedIDs) continue
            val shouldPrune = when (route.kind) {
                ConnectionRouteKind.Relay ->
                    backupRelayEnabled == false || ConnectionRouteKind.Relay in learnedKinds
                ConnectionRouteKind.Tailnet ->
                    ConnectionRouteKind.Tailnet in learnedKinds
                else -> route.kind in learnedKinds
            }
            if (shouldPrune) iterator.remove()
        }
        learned.forEach { route ->
            val previous = entries[route.id]
            entries[route.id] = route.copy(
                network = route.network ?: previous?.network,
                relayCode = route.relayCode ?: previous?.relayCode,
                tlsSHA256 = route.tlsSHA256 ?: previous?.tlsSHA256,
            )
        }
        entries.values.toList() != before
    }

    fun promote(route: ConnectionRoute) = synchronized(lock) {
        entries[route.id] = route
        primaryID = route.id
        silentFailures.remove(route.id)
        silentUntil.remove(route.id)
        betterRouteCooldownUntil.remove(route.id)
    }

    fun markSilent(routeID: String, nowMs: Long = System.currentTimeMillis()) = synchronized(lock) {
        val failures = (silentFailures[routeID] ?: 0) + 1
        silentFailures[routeID] = failures
        val backoffSeconds = min(1_800L, 60L * (1L shl min(failures, 5)))
        silentUntil[routeID] = nowMs + backoffSeconds * 1_000L
    }

    fun markResponsive(routeID: String) = synchronized(lock) {
        silentFailures.remove(routeID)
        silentUntil.remove(routeID)
        betterRouteCooldownUntil.remove(routeID)
    }

    fun markBetterRouteFailed(routeID: String, nowMs: Long = System.currentTimeMillis()) = synchronized(lock) {
        betterRouteCooldownUntil[routeID] = nowMs + BETTER_ROUTE_COOLDOWN_MS
    }

    fun resetSilentBackoff() = synchronized(lock) {
        silentFailures.clear()
        silentUntil.clear()
    }

    fun eligibleFailoverRoutes(
        excludingID: String = primary.id,
        includeSilent: Boolean = false,
        nowMs: Long = System.currentTimeMillis(),
    ): List<ConnectionRoute> = synchronized(lock) {
        entries.values
            .sortedWith(compareBy<ConnectionRoute> { it.kind.priority }.thenBy { it.id })
            .filter { route ->
                route.id != excludingID && (includeSilent || (silentUntil[route.id] ?: 0L) <= nowMs)
            }
    }

    fun eligibleBetterRoutes(
        nowMs: Long = System.currentTimeMillis(),
    ): List<ConnectionRoute> = synchronized(lock) {
        val currentPriority = (entries[primaryID] ?: entries.values.first()).kind.priority
        entries.values
            .sortedWith(compareBy<ConnectionRoute> { it.kind.priority }.thenBy { it.id })
            .filter { route ->
                route.id != primaryID &&
                    route.kind.priority < currentPriority &&
                    (silentUntil[route.id] ?: 0L) <= nowMs &&
                    (betterRouteCooldownUntil[route.id] ?: 0L) <= nowMs
            }
    }

    companion object {
        const val MAX_PERSISTED_ALTERNATES = 4
        const val BETTER_ROUTE_COOLDOWN_MS = 300_000L
    }
}

/**
 * Parallel route racer matching `ConnectionRoutes.swift:304-379`:
 * probes alternate routes concurrently and picks the highest-priority answering route
 * once all higher-priority candidates are silent OR the 500 ms head-start expires.
 */
object ConnectionRouteRacer {
    data class RaceResult(
        val winner: ConnectionRoute?,
        val answeredIDs: Set<String>,
        val silentIDs: Set<String>,
    )

    suspend fun race(
        candidates: List<ConnectionRoute>,
        headStartMs: Long = 500L,
        probe: suspend (ConnectionRoute) -> Boolean,
    ): RaceResult = coroutineScope {
        if (candidates.isEmpty()) return@coroutineScope RaceResult(null, emptySet(), emptySet())
        val ordered = candidates.sortedWith(compareBy<ConnectionRoute> { it.kind.priority }.thenBy { it.id })
        val lock = Any()
        val answered = LinkedHashSet<String>()
        val silent = LinkedHashSet<String>()
        var headStartExpired = headStartMs <= 0L
        val done = CompletableDeferred<ConnectionRoute?>()

        fun evaluate(): ConnectionRoute? {
            for (route in ordered) {
                if (route.id in answered) return route
                if (route.id !in silent && !headStartExpired) return null
            }
            return null
        }

        try {
            if (!headStartExpired) {
                launch {
                    delay(headStartMs)
                    val pick = synchronized(lock) {
                        headStartExpired = true
                        evaluate()
                    }
                    if (pick != null) done.complete(pick)
                }
            }
            ordered.forEach { route ->
                launch(Dispatchers.IO) {
                    val ok = try {
                        probe(route)
                    } catch (cancelled: CancellationException) {
                        // A cancelled child alone does not wake the race's waiter.
                        done.cancel(cancelled)
                        throw cancelled
                    } catch (_: Exception) {
                        false
                    }
                    val (pick, allSettled) = synchronized(lock) {
                        if (ok) answered += route.id else silent += route.id
                        val resolved = evaluate()
                        val settled = answered.size + silent.size >= ordered.size
                        resolved to settled
                    }
                    if (pick != null) {
                        done.complete(pick)
                    } else if (allSettled) {
                        val fallback = synchronized(lock) { ordered.firstOrNull { it.id in answered } }
                        done.complete(fallback)
                    }
                }
            }
            val winner = done.await()
            synchronized(lock) {
                RaceResult(winner, answered.toSet(), silent.toSet())
            }
        } finally {
            coroutineContext.cancelChildren()
        }
    }
}
