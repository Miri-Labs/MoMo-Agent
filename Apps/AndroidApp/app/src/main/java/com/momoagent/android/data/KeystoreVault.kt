package com.momoagent.android.data

import android.content.Context
import android.content.SharedPreferences
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import java.security.KeyStore
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Minimal encrypted key-value contract allowing JVM tests without AndroidKeyStore. */
interface VaultStorage {
    fun getString(key: String): String?
    fun putString(key: String, value: String, commitSync: Boolean = false): Boolean
    fun remove(key: String, commitSync: Boolean = false): Boolean
    fun keysWithPrefix(prefix: String): List<String>
}

/**
 * Hardware-backed AndroidKeyStore AES-256-GCM vault replacing the deprecated
 * `androidx.security:security-crypto` `EncryptedSharedPreferences`.
 *
 * Each value is stored in private SharedPreferences (`MODE_PRIVATE`, excluded from
 * backup via `android:allowBackup="false"`) as `Base64(iv_12B || ciphertext || tag_16B)`
 * with the preference key bound as GCM AAD so ciphertexts cannot be swapped across keys.
 */
class KeystoreVault(
    context: Context,
    private val alias: String = DEFAULT_ALIAS,
    prefsName: String = DEFAULT_PREFS,
) : VaultStorage {
    private val prefs: SharedPreferences =
        context.applicationContext.getSharedPreferences(prefsName, Context.MODE_PRIVATE)

    @Volatile
    private var cachedKey: SecretKey? = null

    @Synchronized
    override fun getString(key: String): String? {
        val encoded = prefs.getString(key, null) ?: return null
        return runCatching {
            val wire = Base64.getDecoder().decode(encoded)
            if (wire.size < MIN_WIRE_BYTES) return null
            val iv = wire.copyOfRange(0, IV_BYTES)
            val cipher = Cipher.getInstance(TRANSFORMATION)
            cipher.init(Cipher.DECRYPT_MODE, getOrCreateKey(), GCMParameterSpec(GCM_TAG_BITS, iv))
            cipher.updateAAD(key.toByteArray(Charsets.UTF_8))
            cipher.doFinal(wire, IV_BYTES, wire.size - IV_BYTES).toString(Charsets.UTF_8)
        }.getOrNull()
    }

    @Synchronized
    override fun putString(key: String, value: String, commitSync: Boolean): Boolean {
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, getOrCreateKey())
        cipher.updateAAD(key.toByteArray(Charsets.UTF_8))
        val iv = cipher.iv
        require(iv.size == IV_BYTES) { "Unexpected GCM IV length: ${iv.size}" }
        val sealed = cipher.doFinal(value.toByteArray(Charsets.UTF_8))
        val wire = ByteArray(IV_BYTES + sealed.size).apply {
            System.arraycopy(iv, 0, this, 0, IV_BYTES)
            System.arraycopy(sealed, 0, this, IV_BYTES, sealed.size)
        }
        val encoded = Base64.getEncoder().encodeToString(wire)
        val editor = prefs.edit().putString(key, encoded)
        return if (commitSync) editor.commit() else {
            editor.apply()
            true
        }
    }

    @Synchronized
    override fun remove(key: String, commitSync: Boolean): Boolean {
        val editor = prefs.edit().remove(key)
        return if (commitSync) editor.commit() else {
            editor.apply()
            true
        }
    }

    @Synchronized
    override fun keysWithPrefix(prefix: String): List<String> =
        prefs.all.keys.filter { it.startsWith(prefix) }

    private fun getOrCreateKey(): SecretKey {
        cachedKey?.let { return it }
        val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
        val existing = keyStore.getKey(alias, null) as? SecretKey
        if (existing != null) {
            cachedKey = existing
            return existing
        }
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEYSTORE)
        val spec = KeyGenParameterSpec.Builder(
            alias,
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

    companion object {
        private const val ANDROID_KEYSTORE = "AndroidKeyStore"
        private const val DEFAULT_ALIAS = "momo_agent_vault_aes256_v2"
        private const val DEFAULT_PREFS = "momo_secure_v2"
        private const val TRANSFORMATION = "AES/GCM/NoPadding"
        private const val IV_BYTES = 12
        private const val GCM_TAG_BITS = 128
        private const val MIN_WIRE_BYTES = IV_BYTES + 16
    }
}
