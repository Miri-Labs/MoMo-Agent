package com.momoagent.android.data

import android.content.Context
import java.util.UUID
import kotlinx.serialization.Serializable
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json

// Import one snapshot, never merge an older Mac's credential or outbox into an
// existing pairing. A failed commit must leave the encrypted source for a retry.
internal fun importLegacyPairing(vault: VaultStorage, values: Map<String, String>): Boolean {
    if (values.isEmpty()) return true
    val existing = vault.keysWithPrefix("").toSet()
    val identityKeys = setOf("credential", "connection", "pending")
    if (existing.any { it in identityKeys } && identityKeys.any { vault.getString(it) != values[it] }) {
        return false
    }
    val snapshot = values.mapValues { (key, value) -> vault.getString(key) ?: value }
    return vault.commitStrings(snapshot) && snapshot.all { (key, value) -> vault.getString(key) == value }
}

data class StoredPairing(
    val connection: AgentConnection,
    val credential: String,
)

@Serializable
data class StoredPending(
    val invitation: PairingInvitation,
    val credential: String,
    val requestID: String? = null,
)

/**
 * Stores Mac pairing credentials, outbox checkpoints, device/library IDs, and
 * reading state behind native AndroidKeyStore AES-256-GCM encryption.
 */
class PairingStore(private val vault: VaultStorage) {
    constructor(context: Context) : this(KeystoreVault(context))

    private val json = Json { ignoreUnknownKeys = true }

    fun load(): StoredPairing? {
        val credential = vault.getString(KEY_CREDENTIAL) ?: return null
        val raw = vault.getString(KEY_CONNECTION) ?: return null
        return runCatching {
            val connection = json.decodeFromString<AgentConnection>(raw)
            if (!ConnectionRoute.sameContextOrigin(connection.baseURL, connection.dataURL)) return null
            StoredPairing(connection, credential)
        }.getOrNull()
    }

    @Synchronized
    fun save(connection: AgentConnection, credential: String): Boolean = vault.commitStrings(
        mapOf(KEY_CONNECTION to json.encodeToString(connection), KEY_CREDENTIAL to credential),
    )

    private fun outboxPrefix(connection: AgentConnection) =
        "outbox.${connection.workspaceID}.${connection.assistantID}.${connection.instanceID}."

    fun pendingSends(connection: AgentConnection): List<String> =
        vault.keysWithPrefix(outboxPrefix(connection)).mapNotNull { vault.getString(it) }

    @Synchronized
    fun checkpointSend(connection: AgentConnection, id: String, payload: String?) {
        val key = outboxPrefix(connection) + id
        if (payload == null) {
            check(vault.remove(key, commitSync = true)) { "Failed to clear outbox checkpoint." }
            return
        }
        val current = load()?.connection
        check(current != null && sameIdentity(current, connection)) { "Pairing changed; reopen chat." }
        check(vault.putString(key, payload, commitSync = true)) { "Failed to persist outgoing message." }
    }

    @Synchronized
    fun clear() {
        check(vault.clear()) { "Failed to clear pairing vault." }
    }

    fun loadPending(): StoredPending? {
        val raw = vault.getString(KEY_PENDING) ?: return null
        return runCatching { json.decodeFromString<StoredPending>(raw) }.getOrNull()
    }

    fun savePending(pending: StoredPending): Boolean =
        vault.putString(KEY_PENDING, json.encodeToString(pending), commitSync = true)

    fun clearPending() {
        vault.remove(KEY_PENDING, commitSync = true)
    }

    fun loadSetupStep(): String? = vault.getString(KEY_SETUP)

    fun saveSetupStep(step: String) {
        vault.putString(KEY_SETUP, step)
    }

    fun loadReadingPosition(sessionID: String): String? = vault.getString("reading.$sessionID")

    fun saveReadingPosition(sessionID: String, value: String?) {
        if (value == null) vault.remove("reading.$sessionID")
        else vault.putString("reading.$sessionID", value)
    }

    /** Stable per-pairing UUID sent as `device_id` when uploading audio chunks to Mac. */
    @Synchronized
    fun deviceID(): String =
        vault.getString(KEY_DEVICE_ID) ?: UUID.randomUUID().toString().lowercase().also {
            vault.putString(KEY_DEVICE_ID, it, commitSync = true)
        }

    /** Stable per-pairing library UUID grouping this Android phone's recordings on Mac. */
    @Synchronized
    fun libraryID(): String =
        vault.getString(KEY_LIBRARY_ID) ?: UUID.randomUUID().toString().lowercase().also {
            vault.putString(KEY_LIBRARY_ID, it, commitSync = true)
        }

    fun loadDayStartHour(): Int =
        vault.getString(KEY_DAY_START_HOUR)?.toIntOrNull()?.coerceIn(0, 23) ?: DEFAULT_DAY_START_HOUR

    fun saveDayStartHour(hour: Int) {
        vault.putString(KEY_DAY_START_HOUR, hour.coerceIn(0, 23).toString())
    }

    fun loadDeviceTelemetryEnabled(): Boolean =
        vault.getString(KEY_DEVICE_TELEMETRY_ENABLED)?.toBooleanStrictOrNull() ?: true

    fun saveDeviceTelemetryEnabled(enabled: Boolean) {
        vault.putString(KEY_DEVICE_TELEMETRY_ENABLED, enabled.toString())
    }

    private fun sameIdentity(first: AgentConnection, second: AgentConnection): Boolean =
        first.workspaceID.equals(second.workspaceID, ignoreCase = true) &&
            first.assistantID.equals(second.assistantID, ignoreCase = true) &&
            first.instanceID.equals(second.instanceID, ignoreCase = true)

    private companion object {
        const val KEY_CONNECTION = "connection"
        const val KEY_CREDENTIAL = "credential"
        const val KEY_PENDING = "pending"
        const val KEY_SETUP = "setup"
        const val KEY_DEVICE_ID = "android_device_id"
        const val KEY_LIBRARY_ID = "android_library_id"
        const val KEY_DAY_START_HOUR = "day_start_hour"
        const val KEY_DEVICE_TELEMETRY_ENABLED = "device_telemetry_enabled"
        const val DEFAULT_DAY_START_HOUR = 8
    }
}
