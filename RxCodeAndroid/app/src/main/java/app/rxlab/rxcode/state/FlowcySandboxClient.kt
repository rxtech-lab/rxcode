package app.rxlab.rxcode.state

import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.channels.trySendBlocking
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.single
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import okhttp3.Call
import okhttp3.Callback
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import java.io.IOException

@Serializable
internal data class SandboxSession(
    val id: String,
    val title: String? = null,
    val agentName: String? = null,
    val agentId: String? = null,
    val provider: String,
    val source: String,
    val status: String,
    val runtime: String,
    val command: String,
    val createdAt: String,
    val image: String? = null,
    val externalSandboxId: String? = null,
    val conversationId: String? = null,
    val lastActivityAt: String? = null,
    val durationMs: Long? = null,
    val timeoutMs: Long? = null,
    val idleTimeoutMs: Long? = null,
    val estimatedCostUsd: Double? = null,
    val exitCode: Int? = null,
    val stdout: String? = null,
    val stderr: String? = null,
    val error: String? = null,
    val finishedAt: String? = null,
    val terminatedAt: String? = null,
) {
    val isActive get() = status == "starting" || status == "running"
}

@Serializable
internal data class SandboxPage(
    val items: List<SandboxSession>,
    val pagination: Pagination,
    val summary: Summary,
) {
    @Serializable data class Pagination(val nextCursor: String? = null, val hasMore: Boolean)
    @Serializable data class Summary(
        val active: Int,
        val activeProvider: String? = null,
        val scaleToZeroEnabled: Boolean? = null,
    )
}

@Serializable
internal data class SandboxDetail(
    val session: SandboxSession,
    val logs: List<SandboxEvent.Log>,
    val outputFiles: List<SandboxFile>,
)

@Serializable
internal data class SandboxFile(
    val id: String,
    val filename: String,
    val status: String,
    val contentType: String? = null,
    val sizeBytes: Long? = null,
)

internal sealed interface SandboxEvent {
    @Serializable data class Log(val seq: Int, val stream: String, val text: String) : SandboxEvent
    @Serializable data class Status(
        val status: String,
        val exitCode: Int? = null,
        val durationMs: Long? = null,
        val error: String? = null,
        val finishedAt: String? = null,
        val terminatedAt: String? = null,
    ) : SandboxEvent
    @Serializable data class Done(val status: String) : SandboxEvent
}

internal class FlowcySandboxClient(private val account: GroupFlowcyClient) {
    private val base = "https://www.flowcy.dev/api/v1/".toHttpUrl()
    private val http = OkHttpClient.Builder().followRedirects(false).build()
    private val json = Json { ignoreUnknownKeys = true }

    @Serializable private data class Termination(val reason: String)
    @Serializable private data class Terminated(val session: SandboxSession)
    @Serializable private data class Download(val url: String)
    @Serializable private data class ErrorBody(val error: String)
    private class HTTPError(val code: Int, message: String) : IOException(message)

    suspend fun list(status: String, cursor: String?): SandboxPage {
        val url = endpoint("sandboxes").newBuilder()
            .addQueryParameter("status", status).addQueryParameter("pageSize", "25")
        if (cursor != null) url.addQueryParameter("cursor", cursor)
        return request(url.build())
    }

    suspend fun detail(id: String): SandboxDetail = request(endpoint("sandboxes", id))

    suspend fun terminate(id: String): SandboxSession =
        request<Terminated>(
            endpoint("sandboxes", id, "terminate"),
            json.encodeToString(Termination("Terminated from RxCode Mobile")),
        ).session

    suspend fun download(id: String): String {
        val result = request<Download>(endpoint("agent", "cloud", "attachments", id, "download"))
        val url = result.url.toHttpUrlOrNull()
        check(url != null && url.isHttps && url.username.isEmpty() && url.password.isEmpty()) {
            "Flowcy returned an invalid download URL."
        }
        return url.toString()
    }

    fun logs(id: String, afterSeq: Int): Flow<SandboxEvent> {
        val url = endpoint("sandboxes", id, "logs", "stream").newBuilder()
            .addQueryParameter("afterSeq", afterSeq.toString()).build()
        return authenticated(Request.Builder().url(url).header("Accept", "text/event-stream")) { response, emit ->
            val body = checkNotNull(response.body)
            check(body.contentType()?.let { it.type == "text" && it.subtype == "event-stream" } == true) {
                "Flowcy returned an invalid log stream."
            }
            var event = ""
            val data = mutableListOf<String>()
            val source = body.source()
            while (true) {
                val line = source.readUtf8Line() ?: break
                if (line.isEmpty()) {
                    val payload = data.joinToString("\n")
                    if (data.isNotEmpty()) {
                        val update = when (event) {
                            "log" -> json.decodeFromString<SandboxEvent.Log>(payload)
                            "status" -> json.decodeFromString<SandboxEvent.Status>(payload)
                            "done" -> json.decodeFromString<SandboxEvent.Done>(payload)
                            else -> null
                        }
                        if (update != null && !emit(update)) break
                        if (update is SandboxEvent.Done) break
                    }
                    data.clear()
                    event = ""
                    continue
                }
                val value = line.substringAfter(':', "").removePrefix(" ")
                when (line.substringBefore(':')) {
                    "event" -> event = value
                    "data" -> data.add(value)
                }
            }
        }
    }

    private fun endpoint(vararg path: String): HttpUrl = base.newBuilder().apply {
        path.forEach { addPathSegment(it) }
    }.build()

    private suspend inline fun <reified T> request(url: HttpUrl, body: String? = null): T {
        val builder = Request.Builder().url(url)
        if (body != null) builder.post(body.toRequestBody("application/json".toMediaType()))
        return authenticated(builder) { response, emit ->
            emit(json.decodeFromString<T>(checkNotNull(response.body).string()))
        }.single()
    }

    private fun <T> authenticated(
        builder: Request.Builder, consume: (Response, (T) -> Boolean) -> Unit,
    ): Flow<T> = flow {
        val token = account.accessToken()
        try {
            execute(builder.header("Authorization", "Bearer $token").build(), consume).collect { emit(it) }
        } catch (e: HTTPError) {
            if (e.code != 401) throw e
            val refreshed = account.accessToken(rejected = token)
            execute(builder.header("Authorization", "Bearer $refreshed").build(), consume).collect { emit(it) }
        }
    }

    private fun <T> execute(request: Request, consume: (Response, (T) -> Boolean) -> Unit): Flow<T> = callbackFlow {
        val call = http.newCall(request)
        call.enqueue(object : Callback {
            override fun onFailure(call: Call, e: IOException) { close(e) }

            override fun onResponse(call: Call, response: Response) {
                try {
                    response.use {
                        if (!it.isSuccessful) {
                            val message = runCatching { json.decodeFromString<ErrorBody>(it.body!!.string()).error }.getOrNull()
                            throw HTTPError(it.code, message ?: "Flowcy request failed (HTTP ${it.code}).")
                        }
                        consume(it) { value -> trySendBlocking(value).isSuccess }
                    }
                    close()
                } catch (e: Exception) {
                    close(e)
                }
            }
        })
        awaitClose { call.cancel() }
    }
}
