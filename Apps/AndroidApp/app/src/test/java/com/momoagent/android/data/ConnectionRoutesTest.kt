package com.momoagent.android.data

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ConnectionRoutesTest {
    private val validRelayCode = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"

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
