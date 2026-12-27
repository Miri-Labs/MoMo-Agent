package com.momoagent.android.data

import java.io.BufferedReader
import java.io.BufferedWriter
import java.io.File
import java.io.InputStreamReader
import java.io.OutputStreamWriter
import java.util.Base64
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test

/**
 * Real cross-language cryptographic interoperability test driving this repository's actual
 * Mac Python `Apps/MacApp/Access/relay_crypto.py` responder against Android's Kotlin
 * `RelayCipher` initiator over P-256 ECDH + HKDF-SHA256 + AES-256-GCM.
 */
class PythonRelayCryptoInteropTest {
    private val json = Json { ignoreUnknownKeys = true }

    @Test
    fun kotlinInitiatorInteroperatesBidirectionallyWithMacPythonRelayCrypto() {
        val repoRoot = findRepoRoot()
        assumeTrue("Repo root containing Apps/MacApp/Access/relay_crypto.py not found", repoRoot != null)
        val cryptoFile = File(repoRoot!!, "Apps/MacApp/Access/relay_crypto.py")
        assumeTrue("relay_crypto.py missing", cryptoFile.exists())

        val relayCode = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"
        val pyDriver = """
            import base64, json, sys
            sys.path.insert(0, ${quote(cryptoFile.parentFile!!.absolutePath)})
            import relay_crypto

            code = sys.argv[1]
            cipher = relay_crypto.RelayCipher(code)
            print(json.dumps({"token": relay_crypto.routing_token(code)}), flush=True)

            # 1. Receive client hi -> emit server hi
            hi_in = json.loads(sys.stdin.readline())
            hi_out = cipher.handshake(hi_in)
            print(json.dumps(hi_out), flush=True)

            # 2. Receive client ok -> finish handshake
            ok_in = json.loads(sys.stdin.readline())
            assert cipher.handshake(ok_in) is None and cipher.ready
            print(json.dumps({"ready": True}), flush=True)

            # 3. Open two sealed client frames and reply with two sealed server frames
            for i in range(2):
                wire_b64 = json.loads(sys.stdin.readline())["wire"]
                plain = cipher.open(base64.b64decode(wire_b64))
                reply = {"t": "hres", "id": plain["id"], "status": 200, "echo": plain["msg"], "seq": i}
                sealed = cipher.seal(reply)
                print(json.dumps({"wire": base64.b64encode(sealed).decode()}), flush=True)
        """.trimIndent()

        val process = runCatching {
            ProcessBuilder("python3", "-c", pyDriver, relayCode)
                .redirectErrorStream(false)
                .start()
        }.getOrNull()
        assumeTrue("python3 unavailable", process != null)

        try {
            val reader = BufferedReader(InputStreamReader(process!!.inputStream, Charsets.UTF_8))
            val writer = BufferedWriter(OutputStreamWriter(process.outputStream, Charsets.UTF_8))

            val firstLine = reader.readLine()
            val stderrIfEmpty = if (firstLine == null) {
                process.errorStream.bufferedReader().readText()
            } else {
                ""
            }
            assumeTrue("Python cryptography library unavailable: $stderrIfEmpty", firstLine != null)

            // 1. Verify routing token byte-for-byte match
            val pyToken = json.parseToJsonElement(firstLine!!).jsonObject["token"]!!.jsonPrimitive.content
            assertEquals(pyToken, RelayCipher.routingToken(relayCode))

            // 2. Complete P-256 ECDH + HKDF-SHA256 handshake
            val kotlinCipher = RelayCipher(relayCode)
            val clientHi = kotlinCipher.startHandshake()
            writer.write(clientHi)
            writer.newLine()
            writer.flush()

            val serverHiRaw = reader.readLine()!!
            val clientOk = kotlinCipher.finishHandshake(serverHiRaw)
            writer.write(clientOk)
            writer.newLine()
            writer.flush()

            val readyObj = json.parseToJsonElement(reader.readLine()!!).jsonObject
            assertEquals("true", readyObj["ready"]!!.jsonPrimitive.content)

            // 3. Bidirectional AES-256-GCM sealed frame exchange (multiple frames -> verifies counter increments)
            val messages = listOf("hello-mac-v0.8.38", "你好 MoMo Agent 端到端加密")
            messages.forEachIndexed { idx, msg ->
                val req = buildJsonObject {
                    put("t", JsonPrimitive("hreq"))
                    put("id", JsonPrimitive("call-$idx"))
                    put("msg", JsonPrimitive(msg))
                }
                val sealedToMac = kotlinCipher.seal(req.toString().toByteArray(Charsets.UTF_8))
                val envelope = buildJsonObject {
                    put("wire", JsonPrimitive(Base64.getEncoder().encodeToString(sealedToMac)))
                }
                writer.write(envelope.toString())
                writer.newLine()
                writer.flush()

                val replyRaw = reader.readLine()!!
                val replyWireB64 = json.parseToJsonElement(replyRaw).jsonObject["wire"]!!.jsonPrimitive.content
                val openedBytes = kotlinCipher.open(Base64.getDecoder().decode(replyWireB64))
                val opened: JsonObject = json.parseToJsonElement(openedBytes.toString(Charsets.UTF_8)).jsonObject
                assertEquals("hres", opened["t"]?.jsonPrimitive?.content)
                assertEquals("call-$idx", opened["id"]?.jsonPrimitive?.content)
                assertEquals(msg, opened["echo"]?.jsonPrimitive?.content)
                assertEquals(idx.toString(), opened["seq"]?.jsonPrimitive?.content)
            }
            assertEquals(0, process.waitFor())
        } finally {
            process!!.destroyForcibly()
        }
    }

    private fun findRepoRoot(): File? {
        var dir: File? = File(System.getProperty("user.dir") ?: ".").absoluteFile
        repeat(6) {
            if (dir != null && File(dir, "Apps/MacApp/Access/relay_crypto.py").exists()) return dir
            dir = dir?.parentFile
        }
        return null
    }

    private fun quote(path: String): String = "\"${path.replace("\\", "\\\\").replace("\"", "\\\"")}\""
}
