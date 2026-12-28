@file:Suppress("DEPRECATION") // Only the v0.6.1 migration reads EncryptedSharedPreferences.

package com.momoagent.android.data

import android.content.Context
import android.content.SharedPreferences
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Log
import androidx.security.crypto.EncryptedSharedPreferences
import androidx.security.crypto.MasterKey
import java.io.File
import java.security.InvalidKeyException
import java.security.KeyStore
import java.security.MessageDigest
import java.security.UnrecoverableKeyException
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Minimal encrypted key-value contract allowing JVM tests without AndroidKeyStore. */
interface VaultStorage {
    fun getString(key: String): String?
    fun putString(key: String, value: String, commitSync: Boolean = false): Boolean
    fun commitStrings(values: Map<String, String>): Boolean
    fun clear(): Boolean
    fun remove(key: String, commitSync: Boolean = false): Boolean
    fun keysWithPrefix(prefix: String): List<String>
}

internal fun clearPairingPreferences(deleteLegacy: () -> Boolean, clearCurrent: () -> Boolean): Boolean {
    val legacyCleared: Boolean
    val currentCleared: Boolean
    try {
        legacyCleared = deleteLegacy()
    } finally {
        currentCleared = clearCurrent()
    }
    return legacyCleared && currentCleared
}

internal fun <T> retryInvalidatedKey(reset: () -> Unit, operation: () -> T): T = try {
    operation()
} catch (error: Exception) {
    // KeyPermanentlyInvalidatedException is an InvalidKeyException. Never rotate on
    // an authentication-tag failure, an unrelated provider error or an I/O error.
    if (error !is InvalidKeyException && error !is UnrecoverableKeyException) throw error
    reset()
    operation()
}

internal fun commitAndDeleteBlobs(
    commitSync: Boolean,
    obsoleteBlobs: List<File>,
    commitPrefs: (Boolean) -> Boolean,
): Boolean {
    // When deleting any @blob: sidecar file, flush the SharedPreferences update synchronously first
    // so a crash cannot leave a persisted @blob: pointer referencing an unlinked file.
    val committed = commitPrefs(commitSync || obsoleteBlobs.isNotEmpty())
    if (committed) {
        obsoleteBlobs.forEach { file -> runCatching { file.delete() } }
    }
    return committed
}

/** Each encrypted value binds its preference key as AAD. The activity and capture
 * service share a lock and key so neither can keep writing with a rotated key. */
class KeystoreVault(context: Context) : VaultStorage {
    private val app = context.applicationContext
    private val prefs = app.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    init {
        synchronized(lock) {
            try {
                migrateLegacy()
            } catch (error: Exception) {
                // Keep the source intact for a retry, including on temporary Keystore failures.
                Log.w("KeystoreVault", "Legacy pairing migration deferred: ${error.javaClass.simpleName}")
            }
        }
    }

    private fun migrateLegacy() {
        if (app.getSharedPreferences(LEGACY_PREFS, Context.MODE_PRIVATE).all.isEmpty()) return
        val masterKey = MasterKey.Builder(app).setKeyScheme(MasterKey.KeyScheme.AES256_GCM).build()
        val legacy = EncryptedSharedPreferences.create(
            app, LEGACY_PREFS, masterKey,
            EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_SIV,
            EncryptedSharedPreferences.PrefValueEncryptionScheme.AES256_GCM,
        )
        val values = legacy.all.mapValues { (_, value) -> value as String }
        if (importLegacyPairing(this, values)) check(app.deleteSharedPreferences(LEGACY_PREFS))
    }

    override fun getString(key: String): String? = synchronized(lock) {
        val encoded = prefs.getString(key, null) ?: return null
        try {
            val wire = if (encoded.startsWith(BLOB_MARKER)) {
                val blob = File(blobDir(), encoded.removePrefix(BLOB_MARKER))
                if (!blob.isFile) return null
                blob.readBytes()
            } else {
                Base64.getDecoder().decode(encoded)
            }
            if (wire.size < MIN_WIRE_BYTES) return null
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(Cipher.DECRYPT_MODE, getOrCreateKey(), GCMParameterSpec(GCM_TAG_BITS, wire, 0, IV_BYTES))
            cipher.updateAAD(key.toByteArray())
            cipher.doFinal(wire, IV_BYTES, wire.size - IV_BYTES).toString(Charsets.UTF_8)
        } catch (error: InvalidKeyException) {
            cachedKey = null
            Log.w("KeystoreVault", "Vault key handle refreshed on read: ${error.javaClass.simpleName}")
            null
        } catch (error: Exception) {
            Log.w("KeystoreVault", "Vault read failed: ${error.javaClass.simpleName}")
            null
        }
    }

    private fun sealBytes(key: String, plain: ByteArray): ByteArray {
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, getOrCreateKey())
        cipher.updateAAD(key.toByteArray())
        val iv = cipher.iv
        require(iv.size == IV_BYTES) { "Unexpected GCM IV length: ${iv.size}" }
        return iv + cipher.doFinal(plain)
    }

    private fun seal(key: String, value: String): String =
        Base64.getEncoder().encodeToString(sealBytes(key, value.toByteArray()))

    private fun blobDir(): File = File(app.filesDir, BLOB_DIR)

    private fun blobNameFor(key: String): String =
        MessageDigest.getInstance("SHA-256").digest(key.toByteArray())
            .joinToString("") { "%02x".format(it) } + ".enc"

    override fun putString(key: String, value: String, commitSync: Boolean) =
        write(mapOf(key to value), commitSync)

    override fun commitStrings(values: Map<String, String>) = write(values, true)

    private fun write(values: Map<String, String>, commitSync: Boolean): Boolean = synchronized(lock) {
        try {
            retryInvalidatedKey(reset = {
                cachedKey = null
                keyStore().deleteEntry(ALIAS)
                runCatching { blobDir().deleteRecursively() }
                check(prefs.edit().clear().commit())
            }) {
                val editor = prefs.edit()
                val obsoleteBlobs = mutableListOf<File>()
                for ((key, value) in values) {
                    val blobName = blobNameFor(key)
                    val blobFile = File(blobDir(), blobName)
                    if (value.length > SPILL_THRESHOLD_CHARS) {
                        val sealed = sealBytes(key, value.toByteArray())
                        blobFile.parentFile?.mkdirs()
                        val tmp = File(blobFile.parentFile, "$blobName.tmp")
                        tmp.writeBytes(sealed)
                        if (!tmp.renameTo(blobFile)) {
                            blobFile.writeBytes(sealed)
                            tmp.delete()
                        }
                        editor.putString(key, "$BLOB_MARKER$blobName")
                    } else {
                        if (blobFile.exists()) obsoleteBlobs.add(blobFile)
                        editor.putString(key, seal(key, value))
                    }
                }
                commitAndDeleteBlobs(commitSync, obsoleteBlobs) { sync -> editor.finish(sync) }
            }
        } catch (error: Exception) {
            Log.w("KeystoreVault", "Vault write failed: ${error.javaClass.simpleName}")
            false
        }
    }

    override fun clear(): Boolean = synchronized(lock) {
        runCatching { blobDir().deleteRecursively() }
        clearPairingPreferences(
            deleteLegacy = { app.deleteSharedPreferences(LEGACY_PREFS) },
            clearCurrent = { prefs.edit().clear().commit() },
        )
    }

    override fun remove(key: String, commitSync: Boolean): Boolean = synchronized(lock) {
        val blobFile = File(blobDir(), blobNameFor(key))
        val obsoleteBlobs = if (blobFile.exists()) listOf(blobFile) else emptyList()
        commitAndDeleteBlobs(commitSync, obsoleteBlobs) { sync -> prefs.edit().remove(key).finish(sync) }
    }

    private fun SharedPreferences.Editor.finish(sync: Boolean): Boolean {
        if (sync) return commit()
        apply()
        return true
    }

    override fun keysWithPrefix(prefix: String): List<String> = synchronized(lock) {
        prefs.all.keys.filter { it.startsWith(prefix) }
    }

    private fun keyStore() = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }

    private fun getOrCreateKey(): SecretKey {
        cachedKey?.let { return it }
        val existing = keyStore().getKey(ALIAS, null) as? SecretKey
        if (existing != null) return existing.also { cachedKey = it }
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEYSTORE)
        val spec = KeyGenParameterSpec.Builder(
            ALIAS,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setRandomizedEncryptionRequired(true)
            .build()
        generator.init(spec)
        return generator.generateKey().also { cachedKey = it }
    }

    private companion object {
        val lock = Any()
        var cachedKey: SecretKey? = null
        const val ANDROID_KEYSTORE = "AndroidKeyStore"
        const val ALIAS = "momo_agent_vault_aes256_v2"
        const val PREFS = "momo_secure_v2"
        const val LEGACY_PREFS = "momo_secure"
        const val TRANSFORMATION = "AES/GCM/NoPadding"
        const val IV_BYTES = 12
        const val GCM_TAG_BITS = 128
        const val MIN_WIRE_BYTES = IV_BYTES + 16
        const val BLOB_DIR = "vault-blobs"
        const val BLOB_MARKER = "@blob:"
        const val SPILL_THRESHOLD_CHARS = 262_144
    }
}
