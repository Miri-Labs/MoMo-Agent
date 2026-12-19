package com.momoagent.android.data

import com.momoagent.android.remote.learnedRoutes
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ConnectionRoutesTest {
    private val validRelayCode = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"

    @Test
    fun sparseMacAdvertisementKeepsPairedLanPinWhenOtherRoutesChange() {
        val primary = ConnectionRoute.from("https://mac.example.com")!!
        val lan = ConnectionRoute.from("https://192.168.1.42:8767", network = "lan", tlsSHA256 = "a".repeat(64))!!
        val catalog = ConnectionRouteCatalog(primary, listOf(lan))
        val advertised = ReportedDirectEndpoint(lan.baseURL, lan.dataURL)
        assertTrue(catalog.learn(listOf(advertised, ReportedDirectEndpoint("https://mac.ts.net")), null))
        assertEquals(lan, catalog.alternates().single { it.id == lan.id })
        catalog.promote(lan)
        catalog.learn(listOf(advertised), null)
        assertEquals(lan, catalog.primary)
    }

    @Test
    fun defaultPortsShareAnOriginAndRouteIdentityWithoutWeakeningPins() {
        for ((base, port) in listOf("https://mac.example.com" to 443, "http://localhost" to 80)) {
            val implicit = ConnectionRoute.from(base, "$base:$port/context")!!
            val explicit = ConnectionRoute.from("$base:$port", "$base/context")!!
            assertEquals(implicit.id, explicit.id)
            assertNull(ConnectionRoute.from(base, "$base:8767/context"))
            assertNull(ConnectionRoute.from("$base:65536"))
        }
        val pin = "b".repeat(64)
        val paired = ConnectionRoute.from("https://mac.local:443", network = "lan", tlsSHA256 = pin)!!
        val catalog = ConnectionRouteCatalog(paired, emptyList())
        catalog.learn(listOf(ReportedDirectEndpoint("https://mac.local")), null)
        assertEquals(pin, catalog.routes.single().tlsSHA256)
    }

    @Test
    fun everyRouteRequiresSameOriginAndPlainContextPath() {
        val routes = listOf(
            ConnectionRoute.from("https://192.168.1.42:8767", network = "lan", tlsSHA256 = "b".repeat(64))!!,
            ConnectionRoute.from("https://mac.ts.net", network = "tailscale")!!,
            ConnectionRoute.from("https://mac.example.com")!!,
            ConnectionRoute.from("https://relay.example.com", network = "relay", relayCode = validRelayCode)!!,
            ConnectionRoute.from("https://localhost")!!,
        )
        for (route in routes) {
            val base = route.baseURL
            fun parse(data: String) = ConnectionRoute.from(base, data, route.network, route.relayCode, route.tlsSHA256)
            assertEquals(route, parse("$base/context"))
            assertEquals(base, parse(base)?.dataURL)
            for (invalid in listOf(
                "https://other.ts.net/context", base.replace("https:", "http:"),
                base.substringBeforeLast(":8767") + ":9999/context", base.replace("://", "://user@"),
                "$base/context?token", "$base/context#fragment", "$base/other", "$base/%63ontext",
            )) assertNull("${route.kind}: $invalid", parse(invalid))
        }
    }

    @Test
    fun capabilityUpdatePrunesBackupEvenWithoutDirectEndpoints() {
        val relay = ConnectionRoute.from("https://relay.example.com", network = "relay", relayCode = validRelayCode)!!
        val connection = AgentConnection(
            workspaceID = "workspace", assistantID = "assistant", instanceID = "instance",
            baseURL = "https://mac.example.com", dataURL = "https://mac.example.com/context",
            alternateRoutes = listOf(relay),
        )
        assertNull(connection.learnedRoutes(ConnectionMetadata()))
        for (endpoints in listOf(null, emptyList<ReportedDirectEndpoint>())) {
            val meta = ConnectionMetadata(directEndpoints = endpoints, backupRelayEnabled = false)
            val updated = connection.learnedRoutes(meta)!!
            assertEquals(connection.copy(alternateRoutes = emptyList()), updated)
            val live = ConnectionRouteCatalog(connection.primaryRoute()!!, listOf(relay))
            live.syncSnapshot(updated.primaryRoute()!!, updated.alternateRoutes.orEmpty())
            assertTrue(live.alternates().isEmpty())
        }
    }

    @Test
    fun learnsAndRanksReportedEndpointsAndPrunesDisabledBackupRelay() {
        val primary = ConnectionRoute.from(
            baseURL = "http://100.64.0.1:8767",
            dataURL = "http://100.64.0.1:8767/context",
            network = "tailscale",
        )!!
        val catalog = ConnectionRouteCatalog(primary)

        val changed = catalog.learn(
            reported = listOf(
                ReportedDirectEndpoint(
                    baseURL = "https://relay.example.com",
                    dataURL = "https://relay.example.com/context",
                    network = "relay",
                    relayCode = validRelayCode,
                ),
                ReportedDirectEndpoint(
                    baseURL = "https://mac.example.com",
                    dataURL = "https://mac.example.com/context",
                ),
            ),
            backupRelayEnabled = true,
        )
        assertTrue(changed)
        assertEquals(
            listOf(
                ConnectionRouteKind.Tailnet,
                ConnectionRouteKind.DirectHttps,
                ConnectionRouteKind.Relay,
            ),
            catalog.routes.map { it.kind },
        )

        // When backup relay is disabled, non-primary relay is pruned cleanly.
        val pruned = catalog.learn(reported = emptyList(), backupRelayEnabled = false)
        assertTrue(pruned)
        assertTrue(catalog.routes.none { it.kind == ConnectionRouteKind.Relay })
    }

    @Test
    fun silentBackoffAndPromotionWorkAsExpected() {
        val relay = ConnectionRoute.from(
            baseURL = "https://relay.example.com",
            network = "relay",
            relayCode = validRelayCode,
        )!!
        val tailnet = ConnectionRoute.from(
            baseURL = "http://100.64.0.9:8767",
            network = "tailscale",
        )!!
        val catalog = ConnectionRouteCatalog(primary = relay, alternates = listOf(tailnet))

        assertEquals(listOf(tailnet), catalog.eligibleBetterRoutes(nowMs = 1_000L))
        catalog.markSilent(tailnet.id, nowMs = 1_000L)
        assertTrue(catalog.eligibleBetterRoutes(nowMs = 2_000L).isEmpty())
        assertEquals(listOf(tailnet), catalog.eligibleBetterRoutes(nowMs = 200_000L))

        catalog.promote(tailnet)
        assertEquals(tailnet.id, catalog.primary.id)
        assertEquals(listOf(relay), catalog.alternates())
    }
}
