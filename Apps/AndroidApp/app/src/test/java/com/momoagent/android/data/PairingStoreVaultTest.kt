package com.momoagent.android.data

import com.momoagent.android.remote.clearInvalidPending
import java.io.File
import java.nio.file.Files
import java.security.InvalidKeyException
import java.security.UnrecoverableKeyException
import javax.crypto.AEADBadTagException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PairingStoreVaultTest {
    private class InMemoryVault : VaultStorage {
        private val map = LinkedHashMap<String, String>()
        var commitAllowed = true
        override fun commitStrings(values: Map<String, String>): Boolean {
            if (!commitAllowed) return false
            map.putAll(values)
            return true
        }
        override fun clear(): Boolean {
            map.clear()
            return true
        }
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
    fun restoredPairingRequiresSameContextOrigin() {
        val store = PairingStore(InMemoryVault())
        val paired = baseConnection("https://mac.example.org", "lan")
        for (url in listOf("", "https://other.example.org/context", "https://mac.example.org:8443/context")) {
            store.save(paired.copy(dataURL = url), "token")
            assertNull(store.load())
        }
        store.save(paired.copy(dataURL = "https://mac.example.org:443/context"), "token")
        assertEquals("token", store.load()?.credential)
    }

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
    fun rotatesDeviceAndLibraryIDsAndClearsPrivateStateOnUnpair() {
        val vault = InMemoryVault()
        val store = PairingStore(vault)
        store.saveReadingPosition("assistant", "position")
        store.saveDeviceTelemetryEnabled(false)
        store.saveDayStartHour(7)
        store.saveSetupStep("completed")
        val dev1 = store.deviceID()
        val lib1 = store.libraryID()
        assertEquals(dev1, store.deviceID())
        assertEquals(lib1, store.libraryID())
        assertNotEquals(dev1, lib1)

        store.save(baseConnection("https://100.64.0.10:8765", "tailscale"), "cred")
        store.clear()
        assertNull(store.load())
        assertTrue(vault.keysWithPrefix("").isEmpty())
        assertNotEquals(dev1, store.deviceID())
        assertNotEquals(lib1, store.libraryID())
    }

    @Test
    fun migrationRequiresDurableCommitAndPreservesLegacyOutbox() {
        val vault = InMemoryVault()
        val legacy = mapOf(
            "connection" to """{"workspace_id":"ws-prod","assistant_id":"momo-main","instance_id":"mac-uuid-1234","base_url":"https://example.org","data_url":"https://example.org/context","network":"lan"}""",
            "credential" to "old-credential",
            "setup" to "completed",
            "reading.momo-main" to "position",
            "outbox.ws-prod.momo-main.mac-uuid-1234.op-1" to "message",
        )
        vault.commitAllowed = false
        assertFalse(importLegacyPairing(vault, legacy))
        assertTrue(vault.keysWithPrefix("").isEmpty())
        vault.commitAllowed = true
        assertTrue(importLegacyPairing(vault, legacy))
        val store = PairingStore(vault)
        val conn = baseConnection("https://example.org", "lan")
        assertEquals(StoredPairing(conn, "old-credential"), store.load())
        assertEquals("position", store.loadReadingPosition(conn.assistantID))
        assertEquals(listOf("message"), store.pendingSends(conn))
        store.save(conn.copy(instanceID = "other"), "new-credential")
        assertFalse(importLegacyPairing(vault, legacy))
        assertEquals("new-credential", store.load()?.credential)
        store.clear()
        assertTrue(vault.keysWithPrefix("").isEmpty())
    }

    @Test
    fun terminalHttpFailuresRemovePendingButTransientFailuresCanResume() {
        val store = PairingStore(InMemoryVault())
        val invitation = PairingInvitation(1, "MoMoAgent", "id", "https://example.org", "instance", 123.0)
        val pending = StoredPending(invitation, "credential", "request")
        for (status in listOf(400, 401, 403, 404, 410)) {
            store.savePending(pending)
            assertFalse(clearInvalidPending(store, 503))
            assertEquals(pending, store.loadPending())
            assertTrue(clearInvalidPending(store, status))
            assertNull(store.loadPending())
        }
    }

    @Test
    fun invalidatedKeysRetryOnceButAuthenticationErrorsNeverRotate() {
        for (error in listOf(InvalidKeyException(), UnrecoverableKeyException())) {
            var resets = 0
            val value = retryInvalidatedKey({ resets++ }) {
                if (resets == 0) throw error
                "written"
            }
            assertEquals("written", value)
            assertEquals(1, resets)
        }
        var resets = 0
        assertThrows(AEADBadTagException::class.java) {
            retryInvalidatedKey({ resets++ }) { throw AEADBadTagException() }
        }
        assertEquals(0, resets)
        assertThrows(InvalidKeyException::class.java) {
            retryInvalidatedKey({ resets++ }) { throw InvalidKeyException() }
        }
        assertEquals(1, resets)
    }

    @Test
    fun blobDeletionForcesSyncCommitAndPreservesFilesOnCommitFailure() {
        val dir = Files.createTempDirectory("vault-blobs-test").toFile()
        try {
            val blob = File(dir, "sample.enc").apply { writeText("ciphertext") }
            var sawSyncOnFailure: Boolean? = null
            val failed = commitAndDeleteBlobs(commitSync = false, obsoleteBlobs = listOf(blob)) { sync ->
                sawSyncOnFailure = sync
                assertTrue("Blob must still exist before commit completes", blob.exists())
                false
            }
            assertFalse(failed)
            assertEquals(true, sawSyncOnFailure)
            assertTrue("Failed commit must not unlink @blob sidecar", blob.exists())

            var sawSyncOnSuccess: Boolean? = null
            val succeeded = commitAndDeleteBlobs(commitSync = false, obsoleteBlobs = listOf(blob)) { sync ->
                sawSyncOnSuccess = sync
                assertTrue("Blob must still exist while commit is in progress", blob.exists())
                true
            }
            assertTrue(succeeded)
            assertEquals(true, sawSyncOnSuccess)
            assertFalse("Committed update must unlink obsolete @blob sidecar", blob.exists())

            var sawSyncWithoutBlobs: Boolean? = null
            val plain = commitAndDeleteBlobs(commitSync = false, obsoleteBlobs = emptyList()) { sync ->
                sawSyncWithoutBlobs = sync
                true
            }
            assertTrue(plain)
            assertEquals(false, sawSyncWithoutBlobs)
        } finally {
            dir.deleteRecursively()
        }
    }
}
