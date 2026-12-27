package app.rxlab.rxcode.proto

import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.security.SecureRandom
import java.util.Base64
import java.util.UUID
import kotlinx.serialization.json.*
import org.bouncycastle.crypto.params.X25519PrivateKeyParameters
import org.junit.Assert.*
import org.junit.Assume.assumeNotNull
import org.junit.Test

class RuntimePeerTest {
    @Test fun opensCameraAndLegacyInvitations() {
        val host = "ab".repeat(32)
        val raw = buildJsonObject {
            put("id", UUID.randomUUID().toString())
            put("runtime", host)
            put("relay", "wss://relay.example/ws")
            put("expires", System.currentTimeMillis() / 1000.0 - 978307200.0 + 300)
            put("secret", Base64.getEncoder().encodeToString(ByteArray(32)))
        }.toString()
        val token = Base64.getUrlEncoder().encodeToString(raw.toByteArray())
        for (prefix in listOf("https://code.rxlab.app/pair#runtime=", "https://www.flowcy.dev/pair/runtime#")) {
            assertEquals(host, RuntimeInvitation.parse(prefix + token).runtime)
        }
    }

    @Test fun rejectsWrongRouteAndMalformedLinks() {
        val key = X25519PrivateKeyParameters(SecureRandom())
        val peer = RuntimePeer("ac".repeat(32), key)
        assertThrows(IllegalArgumentException::class.java) {
            peer.response(peer.status(), """{"to":"other"}""")
        }
        assertThrows(IllegalArgumentException::class.java) {
            RuntimeInvitation.parse("https://example.org/pair/runtime#abcd")
        }
    }

    /** Only run against a disposable local Linux container waiting for terminal approval. */
    @Test fun pairWithLinux() {
        val directory = System.getenv("RXCODE_ANDROID_EXCHANGE")
        assumeNotNull(directory)
        val terminal = File(directory, "terminal")
        val invitation = RuntimeInvitation.parse(terminal.useLines { it.first() })
        val peer = RuntimePeer(invitation.runtime, X25519PrivateKeyParameters(SecureRandom()))
        fun send(request: RuntimePeer.Request): JsonObject {
            val connection = URL("http://127.0.0.1:38151/runtime").openConnection() as HttpURLConnection
            return try {
                connection.doOutput = true
                connection.instanceFollowRedirects = false
                connection.readTimeout = 5000
                connection.outputStream.use { it.write(request.bytes.toByteArray()) }
                val response = connection.inputStream.bufferedReader().use { it.readText() }
                assertThrows(IllegalArgumentException::class.java) { peer.response(peer.status(), response) }
                peer.response(request, response)
            } finally { connection.disconnect() }
        }
        val join = peer.request(invitation.join(peer.device))
        val code = invitation.confirmation(peer.device)
        assertTrue(send(join)["code"]?.jsonPrimitive?.content == code)
        assertTrue("error" in send(peer.status()))
        for (i in 0..50) {
            if (terminal.readText().contains("Code " + code + ".")) break
            Thread.sleep(100)
        }
        assertTrue(terminal.readText().contains("Code " + code + "."))
        File(directory, "confirm").writeText("y")
        for (i in 0..50) {
            if ("status" in send(peer.status())) break
            Thread.sleep(100)
        }
        assertTrue("status" in send(peer.status()))
        assertTrue("error" in send(join))
        assertTrue(send(peer.runs()).getValue("runs").jsonArray.isEmpty())
        assertEquals("Unknown run", send(peer.fetch(UUID.randomUUID(), 0))["error"]?.jsonPrimitive?.content)
    }
}
