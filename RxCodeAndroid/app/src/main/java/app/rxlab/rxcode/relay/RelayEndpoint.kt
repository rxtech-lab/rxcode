package app.rxlab.rxcode.relay

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.OkHttpClient
import okhttp3.Request
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonObject
import java.util.concurrent.TimeUnit
import kotlin.time.TimeSource

/** This measures the health endpoint. A load balancer can pick a different node for the socket. */
internal object RelayEndpoint {
    private val client = OkHttpClient.Builder()
        .followRedirects(false)
        .callTimeout(5, TimeUnit.SECONDS)
        .build()

    suspend fun check(relay: String): String = withContext(Dispatchers.IO) {
        val unavailable = "Region unavailable · Latency unavailable"
        runCatching {
            require(relay.startsWith("wss://", true) || relay.startsWith("ws://", true))
            val base = Request.Builder().url(relay).build().url
            require(base.username.isEmpty() && base.password.isEmpty())
            val path = base.encodedPath.trimEnd('/').removeSuffix("/ws")
            val url = base.newBuilder().encodedPath("$path/healthz").query(null).fragment(null).build()
            val start = TimeSource.Monotonic.markNow()
            client.newCall(Request.Builder().url(url).build()).execute().use { response ->
                require(response.code == 200)
                val body = response.peekBody(16384).string()
                summary(body, start.elapsedNow().inWholeMilliseconds)
            }
        }.getOrDefault(unavailable)
    }

    internal fun summary(body: String, ms: Long): String {
        val health = Json.parseToJsonElement(body).jsonObject
        require(health["ok"] == JsonPrimitive(true))
        val region = (health["region"] as? JsonPrimitive)?.takeIf { it.isString }?.content?.trim()?.takeIf {
            it.matches(Regex("[A-Za-z0-9][A-Za-z0-9 ._-]{0,47}")) &&
                it.lowercase() !in setOf("unknown", "unavailable", "null", "none")
        } ?: "Region unavailable"
        val place = if (region.matches(Regex("us-(gov-)?(east|west)-[0-9]+"))) "United States ($region)" else region
        return "$place · ${if (ms == 0L) "<1" else ms} ms"
    }
}
