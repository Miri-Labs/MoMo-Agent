package com.momoagent.android.data

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PairingStoreVaultTest {
    private class InMemoryVault : VaultStorage {
        private val map = LinkedHashMap<String, String>()
        override fun getString(key: String): String? = map[key]
        override fun putString(key: String, value: String, commitSync: Boolean): Boolean {
            map[key] = value
            return true
        }
        override fun remove(key: String, commitSync: Boolean): Boolean {
            map.remove(key)
            return true
        }
        override fun keysWithPrefix(prefix: String): List<String> = map.keys.filter { it.startsWith(prefix) }
    }

    private fun baseConnection(url: String, network: String) = AgentConnection(
        baseURL = url,
        dataURL = "$url/context",
        workspaceID = "ws-prod",
        assistantID = "momo-main",
        instanceID = "mac-uuid-1234",
        network = network,
    )

    @Test
    fun checkpointSendSurvivesRoutePromotionWithSameIdentity() {
        val store = PairingStore(InMemoryVault())
        val relayConn = baseConnection("https://relay.momoagent.ai", "relay")
        val tailnetConn = baseConnection("https://100.64.0.12:8765", "tailscale")

        store.save(relayConn, "cred-abc")
        store.checkpointSend(relayConn, "op-1", """{"operationID":"op-1"}""")
        assertEquals(1, store.pendingSends(relayConn).size)

        // Promote active route to Tailnet (same workspace/assistant/instance identity)
        store.save(tailnetConn, "cred-abc")
        assertEquals(1, store.pendingSends(tailnetConn).size)

        // Old connection reference checkpointing another message succeeds because identity matches
        store.checkpointSend(relayConn, "op-2", """{"operationID":"op-2"}""")
        assertEquals(2, store.pendingSends(tailnetConn).size)

        // Clearing checkpoint removes it cleanly
        store.checkpointSend(tailnetConn, "op-1", null)
        assertEquals(1, store.pendingSends(tailnetConn).size)
    }

    @Test
    fun checkpointSendRejectsDifferentMacIdentity() {
        val store = PairingStore(InMemoryVault())
        val macA = baseConnection("https://100.64.0.10:8765", "tailscale")
        val macB = macA.copy(instanceID = "mac-different-9999")
        store.save(macA, "cred-a")

        var rejected = false
        try {
            store.checkpointSend(macB, "op-x", "{}")
        } catch (_: IllegalStateException) {
            rejected = true
        }
        assertTrue("Expected identity mismatch to throw", rejected)
    }

    @Test
    fun persistsStableDeviceAndLibraryIDsAcrossCallsAndClear() {
        val store = PairingStore(InMemoryVault())
        val dev1 = store.deviceID()
        val lib1 = store.libraryID()
        assertEquals(dev1, store.deviceID())
        assertEquals(lib1, store.libraryID())
        assertNotEquals(dev1, lib1)

        store.save(baseConnection("https://100.64.0.10:8765", "tailscale"), "cred")
        store.clear()
        assertNull(store.load())
        assertEquals("Device ID must stay stable after unpair", dev1, store.deviceID())
        assertEquals("Library ID must stay stable after unpair", lib1, store.libraryID())
    }
}
