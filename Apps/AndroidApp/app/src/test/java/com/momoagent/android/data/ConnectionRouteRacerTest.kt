package com.momoagent.android.data

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ConnectionRouteRacerTest {
    private val validRelayCode = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"

    private val tailnet = ConnectionRoute.from(
        baseURL = "https://100.64.10.20:8765",
        network = "tailscale",
    )!!

    private val relay = ConnectionRoute.from(
        baseURL = "https://relay.momoagent.ai",
        network = "relay",
        relayCode = validRelayCode,
    )!!

    @Test
    fun headStartPrefersTailnetOverFasterRelayWhenTailnetAnswersWithin500ms() = runBlocking {
        val result = ConnectionRouteRacer.race(
            candidates = listOf(relay, tailnet),
            headStartMs = 500L,
        ) { route ->
            if (route.kind == ConnectionRouteKind.Relay) {
                delay(20L)
                true
            } else {
                delay(140L)
                true
            }
        }
        assertEquals(tailnet.id, result.winner?.id)
    }

    @Test
    fun headStartPicksFastRelayOnceHigherPriorityExceeds500ms() = runBlocking {
        val result = ConnectionRouteRacer.race(
            candidates = listOf(relay, tailnet),
            headStartMs = 250L,
        ) { route ->
            if (route.kind == ConnectionRouteKind.Relay) {
                delay(20L)
                true
            } else {
                delay(1_200L)
                true
            }
        }
        assertEquals(relay.id, result.winner?.id)
    }

    @Test(timeout = 5_000L)
    fun cancelledProbeAbortsRaceAndReleasesSiblingInsteadOfReportingSilence() = runBlocking {
        val started = CompletableDeferred<Unit>()
        val released = CompletableDeferred<Unit>()
        try {
            ConnectionRouteRacer.race(listOf(tailnet, relay)) { route ->
                if (route == tailnet) {
                    started.await()
                    throw CancellationException("probe cancelled")
                }
                try {
                    started.complete(Unit)
                    awaitCancellation()
                } finally {
                    released.complete(Unit)
                }
            }
            error("Cancelled probe returned a race result")
        } catch (cancelled: CancellationException) {
            assertEquals("probe cancelled", cancelled.message)
            assertTrue(released.isCompleted)
        }
    }

    @Test
    fun ordinaryProbeFailureStillAllowsFallback() = runBlocking {
        val result = ConnectionRouteRacer.race(listOf(tailnet, relay)) { route ->
            if (route == tailnet) throw java.io.IOException("offline")
            true
        }
        assertEquals(relay, result.winner)
        assertEquals(setOf(tailnet.id), result.silentIDs)
    }

    @Test
    fun betterRouteCooldownSuppressesRepeatedProbesFor300Seconds() {
        val catalog = ConnectionRouteCatalog(primary = relay, alternates = listOf(tailnet))
        val t0 = 1_000_000L
        assertEquals(listOf(tailnet), catalog.eligibleBetterRoutes(nowMs = t0))

        catalog.markBetterRouteFailed(tailnet.id, nowMs = t0)
        assertTrue(catalog.eligibleBetterRoutes(nowMs = t0 + 100_000L).isEmpty())
        assertEquals(
            listOf(tailnet),
            catalog.eligibleBetterRoutes(nowMs = t0 + ConnectionRouteCatalog.BETTER_ROUTE_COOLDOWN_MS + 1L),
        )
    }
}
