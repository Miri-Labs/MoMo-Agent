package com.momoagent.android.data

import java.math.BigInteger
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.KeyFactory
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.MessageDigest
import java.security.SecureRandom
import java.security.interfaces.ECPublicKey
import java.security.spec.ECGenParameterSpec
import java.security.spec.ECParameterSpec
import java.security.spec.ECPoint
import java.security.spec.ECPublicKeySpec
import java.util.Base64
import javax.crypto.Cipher
import javax.crypto.KeyAgreement
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json

/**
 * Initiator-side `relay-e2e/v1` session cipher, byte-for-byte interoperable with
 * `Apps/MacApp/Access/relay_crypto.py` and `Packages/MoMoAgentAgentClient/.../RelayCipher.swift`.
 *
 * Uses standard JCA P-256 ECDH, HKDF-SHA256, and AES-256-GCM with strictly monotonic
 * 64-bit big-endian counters per direction.
 */
class RelayCipher(private val code: String) {
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = false; explicitNulls = false }
    private val random = SecureRandom()

    private var ephemeralKeyPair: KeyPair? = null
    private var clientPublicRaw: ByteArray? = null
    private var clientNonce: ByteArray? = null
    private var c2sKey: SecretKeySpec? = null
    private var s2cKey: SecretKeySpec? = null
    private var ready: Boolean = false
    private var sentCounter: Long = 0L
    private var hasReceived: Boolean = false
    private var receivedCounter: Long = 0L

    init {
        require(isValidRelayCode(code)) { "Invalid relay code format" }
    }

    /** Generates the client `hi` handshake JSON text frame. */
    fun startHandshake(): String {
        check(ephemeralKeyPair == null && !ready) { "Handshake already started" }
        val generator = KeyPairGenerator.getInstance("EC")
        generator.initialize(ECGenParameterSpec("secp256r1"), random)
        val pair = generator.generateKeyPair()
        val pubRaw = encodeUncompressedPoint(pair.public as ECPublicKey)
        val nonce = ByteArray(NONCE_BYTES).also(random::nextBytes)
        ephemeralKeyPair = pair
        clientPublicRaw = pubRaw
        clientNonce = nonce
        return json.encodeToString(
            RelayHandshakeMessage(
                t = "hi",
                epk = b64uEncode(pubRaw),
                n = b64uEncode(nonce),
            ),
        )
    }

    /**
     * Validates the responder `hi` frame, derives directional AES-256-GCM keys,
     * verifies `cr`, and returns the client `ok` JSON text frame.
     */
    fun finishHandshake(serverHelloText: String): String {
        val pair = ephemeralKeyPair ?: throw IllegalStateException("Handshake not started")
        val ownPub = clientPublicRaw ?: throw IllegalStateException("Handshake not started")
        val ownNonce = clientNonce ?: throw IllegalStateException("Handshake not started")
        check(!ready) { "Handshake already complete" }
        if (serverHelloText.toByteArray(Charsets.UTF_8).size > MAX_HANDSHAKE_BYTES) {
            throw IllegalArgumentException("Handshake frame too large")
        }
        val frame = json.decodeFromString(RelayHandshakeMessage.serializer(), serverHelloText)
        if (frame.t != "hi" || frame.epk == null || frame.n == null || frame.cr == null) {
            throw IllegalArgumentException("Invalid server handshake frame")
        }
        val peerPubRaw = b64uDecode(frame.epk)
        val peerNonce = b64uDecode(frame.n)
        val peerConfirm = b64uDecode(frame.cr)
        if (peerPubRaw.size != UNCOMPRESSED_POINT_BYTES ||
            peerNonce.size != NONCE_BYTES ||
            peerConfirm.size != KEY_BYTES
        ) {
            throw IllegalArgumentException("Invalid server handshake field length")
        }

        val ecParams = (pair.public as ECPublicKey).params
        val peerPublic = decodeUncompressedPoint(peerPubRaw, ecParams)
        val agreement = KeyAgreement.getInstance("ECDH")
        agreement.init(pair.private)
        agreement.doPhase(peerPublic, true)
        val sharedSecret = normalizeSharedSecret(agreement.generateSecret())

        val transcript = sha256(PROTOCOL, ownPub, peerPubRaw, ownNonce, peerNonce)
        val salt = code.toByteArray(Charsets.UTF_8)
        val c2s = hkdfSha256(sharedSecret, salt, "c2s|".toByteArray(Charsets.UTF_8) + transcript, KEY_BYTES)
        val s2c = hkdfSha256(sharedSecret, salt, "s2c|".toByteArray(Charsets.UTF_8) + transcript, KEY_BYTES)
        val confirmR = hkdfSha256(sharedSecret, salt, "confirm-r|".toByteArray(Charsets.UTF_8) + transcript, KEY_BYTES)
        val confirmI = hkdfSha256(sharedSecret, salt, "confirm-i|".toByteArray(Charsets.UTF_8) + transcript, KEY_BYTES)

        if (!MessageDigest.isEqual(peerConfirm, confirmR)) {
            throw SecurityException("Relay handshake authentication failed")
        }

        c2sKey = SecretKeySpec(c2s, "AES")
        s2cKey = SecretKeySpec(s2c, "AES")
        ephemeralKeyPair = null
        clientPublicRaw = null
        clientNonce = null
        ready = true

        return json.encodeToString(
            RelayHandshakeMessage(
                t = "ok",
                ci = b64uEncode(confirmI),
            ),
        )
    }

    /** Encrypts a UTF-8 JSON application frame using `c2s` and increments the send counter. */
    @Synchronized
    fun seal(plaintext: ByteArray): ByteArray {
        val key = c2sKey ?: throw IllegalStateException("Relay cipher not ready")
        check(ready) { "Relay cipher not ready" }
        val counter = sentCounter
        if (counter == -1L) {
            throw IllegalStateException("Relay send counter exhausted")
        }
        sentCounter = counter + 1L
        val iv = buildNonce(counter)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key, GCMParameterSpec(GCM_TAG_BITS, iv))
        val sealed = cipher.doFinal(plaintext)
        return ByteArray(IV_BYTES + sealed.size).apply {
            System.arraycopy(iv, 0, this, 0, IV_BYTES)
            System.arraycopy(sealed, 0, this, IV_BYTES, sealed.size)
        }
    }

    /** Decrypts a binary wire frame using `s2c`, rejecting replayed or malformed frames. */
    @Synchronized
    fun open(wire: ByteArray): ByteArray {
        val key = s2cKey ?: throw IllegalStateException("Relay cipher not ready")
        check(ready) { "Relay cipher not ready" }
        if (wire.size < MIN_WIRE_BYTES) {
            throw IllegalArgumentException("Encrypted relay frame too short")
        }
        if (wire[0].toInt() != 0 || wire[1].toInt() != 0 || wire[2].toInt() != 0 || wire[3].toInt() != 0) {
            throw IllegalArgumentException("Invalid relay IV prefix")
        }
        val counter = ByteBuffer.wrap(wire, 4, 8).order(ByteOrder.BIG_ENDIAN).long
        if (hasReceived && java.lang.Long.compareUnsigned(counter, receivedCounter) <= 0) {
            throw SecurityException("Replayed relay frame")
        }
        val iv = wire.copyOfRange(0, IV_BYTES)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(GCM_TAG_BITS, iv))
        val plaintext = cipher.doFinal(wire, IV_BYTES, wire.size - IV_BYTES)
        hasReceived = true
        receivedCounter = counter
        return plaintext
    }

    companion object {
        val PROTOCOL: ByteArray = "relay-e2e/v1".toByteArray(Charsets.UTF_8)
        private val ROUTING_SALT: ByteArray = "relay-e2e/v1/routing".toByteArray(Charsets.UTF_8)
        private val RELAY_CODE_PATTERN = Regex("^[A-Za-z0-9_-]{43}$")
        private const val RELAY_CODE_BYTES = 32
        private const val ROUTING_TOKEN_BYTES = 16
        private const val UNCOMPRESSED_POINT_BYTES = 65
        private const val COORDINATE_BYTES = 32
        private const val NONCE_BYTES = 16
        private const val KEY_BYTES = 32
        private const val IV_BYTES = 12
        private const val GCM_TAG_BITS = 128
        private const val MIN_WIRE_BYTES = 28
        private const val MAX_B64U_LENGTH = 256
        private const val MAX_HANDSHAKE_BYTES = 2_048

        fun isValidRelayCode(code: String?): Boolean {
            if (code == null || !RELAY_CODE_PATTERN.matches(code)) return false
            return runCatching { b64uDecode(code).size == RELAY_CODE_BYTES }.getOrDefault(false)
        }

        fun routingToken(code: String): String {
            require(isValidRelayCode(code)) { "Invalid relay code" }
            val derived = hkdfSha256(
                ikm = code.toByteArray(Charsets.UTF_8),
                salt = ROUTING_SALT,
                info = ByteArray(0),
                length = ROUTING_TOKEN_BYTES,
            )
            return b64uEncode(derived)
        }

        fun hkdfSha256(ikm: ByteArray, salt: ByteArray, info: ByteArray, length: Int): ByteArray {
            require(length in 1..(255 * 32)) { "Invalid HKDF length" }
            val actualSalt = if (salt.isEmpty()) ByteArray(32) else salt
            val prk = hmacSha256(actualSalt, ikm)
            val result = ByteArray(length)
            var offset = 0
            var previous = ByteArray(0)
            var counter = 1
            while (offset < length) {
                val input = ByteArray(previous.size + info.size + 1)
                System.arraycopy(previous, 0, input, 0, previous.size)
                System.arraycopy(info, 0, input, previous.size, info.size)
                input[input.size - 1] = counter.toByte()
                previous = hmacSha256(prk, input)
                val copyLen = minOf(previous.size, length - offset)
                System.arraycopy(previous, 0, result, offset, copyLen)
                offset += copyLen
                counter += 1
            }
            return result
        }

        fun b64uEncode(bytes: ByteArray): String =
            Base64.getUrlEncoder().withoutPadding().encodeToString(bytes)

        fun b64uDecode(value: String): ByteArray {
            if (value.isEmpty() || value.length > MAX_B64U_LENGTH) {
                throw IllegalArgumentException("Invalid base64url field")
            }
            return Base64.getUrlDecoder().decode(value)
        }

        internal fun encodeUncompressedPoint(publicKey: ECPublicKey): ByteArray {
            val point = publicKey.w
            val x = toFixed32(point.affineX)
            val y = toFixed32(point.affineY)
            return ByteArray(UNCOMPRESSED_POINT_BYTES).apply {
                this[0] = 0x04
                System.arraycopy(x, 0, this, 1, COORDINATE_BYTES)
                System.arraycopy(y, 0, this, 1 + COORDINATE_BYTES, COORDINATE_BYTES)
            }
        }

        internal fun decodeUncompressedPoint(bytes: ByteArray, params: ECParameterSpec): ECPublicKey {
            if (bytes.size != UNCOMPRESSED_POINT_BYTES || bytes[0].toInt() != 0x04) {
                throw IllegalArgumentException("Expected 65-byte uncompressed EC point")
            }
            val x = BigInteger(1, bytes.copyOfRange(1, 1 + COORDINATE_BYTES))
            val y = BigInteger(1, bytes.copyOfRange(1 + COORDINATE_BYTES, UNCOMPRESSED_POINT_BYTES))
            val spec = ECPublicKeySpec(ECPoint(x, y), params)
            return KeyFactory.getInstance("EC").generatePublic(spec) as ECPublicKey
        }

        private fun normalizeSharedSecret(raw: ByteArray): ByteArray = when {
            raw.size == COORDINATE_BYTES -> raw
            raw.size < COORDINATE_BYTES -> ByteArray(COORDINATE_BYTES).apply {
                System.arraycopy(raw, 0, this, COORDINATE_BYTES - raw.size, raw.size)
            }
            else -> raw.copyOfRange(raw.size - COORDINATE_BYTES, raw.size)
        }

        private fun toFixed32(value: BigInteger): ByteArray {
            val bytes = value.toByteArray()
            return when {
                bytes.size == COORDINATE_BYTES -> bytes
                bytes.size == COORDINATE_BYTES + 1 && bytes[0].toInt() == 0 ->
                    bytes.copyOfRange(1, bytes.size)
                bytes.size < COORDINATE_BYTES -> ByteArray(COORDINATE_BYTES).apply {
                    System.arraycopy(bytes, 0, this, COORDINATE_BYTES - bytes.size, bytes.size)
                }
                else -> throw IllegalArgumentException("EC coordinate exceeds 32 bytes")
            }
        }

        private fun buildNonce(counter: Long): ByteArray =
            ByteBuffer.allocate(IV_BYTES)
                .order(ByteOrder.BIG_ENDIAN)
                .putInt(0)
                .putLong(counter)
                .array()

        private fun hmacSha256(key: ByteArray, data: ByteArray): ByteArray {
            val mac = Mac.getInstance("HmacSHA256")
            mac.init(SecretKeySpec(key, "HmacSHA256"))
            return mac.doFinal(data)
        }

        private fun sha256(vararg parts: ByteArray): ByteArray {
            val digest = MessageDigest.getInstance("SHA-256")
            parts.forEach(digest::update)
            return digest.digest()
        }
    }
}

@Serializable
internal data class RelayHandshakeMessage(
    val t: String,
    val epk: String? = null,
    val n: String? = null,
    val cr: String? = null,
    val ci: String? = null,
)
