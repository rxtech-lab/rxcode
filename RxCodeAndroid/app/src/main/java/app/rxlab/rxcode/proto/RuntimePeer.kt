package app.rxlab.rxcode.proto

import app.rxlab.rxcode.crypto.Hex
import app.rxlab.rxcode.crypto.SessionCrypto
import kotlinx.serialization.json.*
import org.bouncycastle.crypto.params.X25519PrivateKeyParameters
import org.bouncycastle.crypto.params.X25519PublicKeyParameters
import java.net.URI
import java.util.Base64
import java.util.Locale
import java.util.UUID
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec
import kotlin.math.abs

private const val LINK_PREFIX = "https://code.rxlab.app/pair#runtime="
private const val LEGACY_LINK_PREFIX = "https://www.flowcy.dev/pair/runtime#"
private fun now() = System.currentTimeMillis() / 1000.0 - 978307200.0
private fun JsonObject.string(key: String) = getValue(key).jsonPrimitive.content
private fun UUID.wire() = toString().uppercase(Locale.ROOT)
private fun checkKey(key: String) = require(key.matches(Regex("[0-9a-f]{64}")))

class RuntimeInvitation private constructor(
    val runtime: String,
    val direct: URI?,
    val relay: URI?,
    private val expires: Double,
    private val secret: ByteArray,
    private val id: String,
) {
    companion object {
        fun parse(link: String): RuntimeInvitation {
            require(link.length < 4096)
            val payload = when {
                link.startsWith(LINK_PREFIX) -> link.removePrefix(LINK_PREFIX)
                link.startsWith(LEGACY_LINK_PREFIX) -> link.removePrefix(LEGACY_LINK_PREFIX)
                else -> throw IllegalArgumentException("Invalid runtime link")
            }
            val token = Json.parseToJsonElement(
                Base64.getUrlDecoder().decode(payload).decodeToString()
            ).jsonObject
            val runtime = token.string("runtime").also(::checkKey)
            val direct = token["direct"]?.jsonPrimitive?.content?.let(::URI)
            val relay = token["relay"]?.jsonPrimitive?.content?.let(::URI)
            require(direct != null || relay != null)
            direct?.let { require(it.scheme in setOf("https", "http") && it.host != null && it.userInfo == null) }
            relay?.let { require(it.scheme == "wss" && it.host != null && it.userInfo == null) }
            val expires = token.getValue("expires").jsonPrimitive.double
            val secret = Base64.getDecoder().decode(token.string("secret"))
            require(expires > now() && secret.size == 32)
            return RuntimeInvitation(runtime, direct, relay, expires, secret, UUID.fromString(token.string("id")).wire())
        }
    }

    private fun proof(purpose: String, device: String): ByteArray {
        require(now() < expires)
        checkKey(device)
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(secret, "HmacSHA256"))
        return mac.doFinal(("rxcode/runtime/v1/" + purpose + "/" + id + "/" + runtime + "/" + device).toByteArray())
    }

    fun join(device: String) = buildJsonObject {
        putJsonObject("join") {
            put("invitation", id)
            put("proof", Base64.getEncoder().encodeToString(proof("join", device)))
        }
    }

    fun confirmation(device: String): String {
        val value = proof("confirm", device).take(4).fold(0L) { a, b -> a * 256 + (b.toInt() and 255) }
        return (value % 1000000).toString().padStart(6, '0')
    }
}

/** One runtime per peer. Supply an independent Android Keystore-backed identity for each route pair. */
class RuntimePeer(val runtime: String, private val key: X25519PrivateKeyParameters) {
    val device = Hex.encode(key.generatePublicKey().encoded)
    private val remote = X25519PublicKeyParameters(requireNotNull(Hex.decode(runtime.also(::checkKey))), 0)
    init { require(runtime != device) }

    class Request internal constructor(val id: String, val bytes: String)

    fun request(command: JsonObject): Request {
        val id = UUID.randomUUID().wire()
        val packet = buildJsonObject {
            put("protocolVersion", 1)
            put("sender", device)
            put("recipient", runtime)
            put("id", id)
            put("timestamp", now())
            put("body", command)
        }
        val encrypted = SessionCrypto.seal(packet.toString().toByteArray(), key, remote)
        return Request(id, buildJsonObject {
            put("v", 1)
            put("to", runtime)
            put("from", device)
            put("nonce", Base64.getEncoder().encodeToString(encrypted.nonce))
            put("ct", Base64.getEncoder().encodeToString(encrypted.ciphertext))
        }.toString())
    }

    fun response(request: Request, raw: String): JsonObject {
        require(raw.length <= 10_485_760)
        val envelope = Json.parseToJsonElement(raw).jsonObject
        require(envelope.string("to") == device && envelope.string("from") == runtime && envelope.string("v") == "1")
        val body = SessionCrypto.open(
            Base64.getDecoder().decode(envelope.string("ct")),
            Base64.getDecoder().decode(envelope.string("nonce")), key, remote
        )
        val packet = Json.parseToJsonElement(body.decodeToString()).jsonObject
        require(packet.string("protocolVersion") == "1" && packet.string("id") == request.id)
        require(packet.string("sender") == runtime && packet.string("recipient") == device)
        require(abs(packet.getValue("timestamp").jsonPrimitive.double - now()) < 90)
        return packet.getValue("body").jsonObject
    }

    fun status() = request(buildJsonObject { putJsonObject("status") {} })
    fun runs() = request(buildJsonObject { putJsonObject("runs") {} })
    fun fetch(run: UUID, after: Int) = request(buildJsonObject {
        putJsonObject("fetch") { put("_0", run.wire()); put("after", after) }
    })
    fun decide(run: UUID, approval: UUID, allow: Boolean) = request(buildJsonObject {
        putJsonObject("decide") { put("_0", run.wire()); put("approval", approval.wire()); put("allow", allow) }
    })
    fun interrupt(run: UUID) = request(buildJsonObject {
        putJsonObject("interrupt") { put("_0", run.wire()) }
    })
    fun submit(id: UUID, workspace: UUID?, agent: UUID?, parent: UUID?, provider: String, model: String?, prompt: String) =
        request(buildJsonObject {
            putJsonObject("submit") {
                putJsonObject("_0") {
                    put("id", id.wire())
                    workspace?.let { put("workspace", it.wire()) }
                    agent?.let { put("agent", it.wire()) }
                    parent?.let { put("parent", it.wire()) }
                    put("provider", provider)
                    model?.let { put("model", it) }
                    put("prompt", prompt)
                }
            }
        })
}
