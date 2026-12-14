package app.rxlab.rxcode.ui.autopilot

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.text.format.Formatter
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.*
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import app.rxlab.rxcode.state.FlowcySandboxClient
import app.rxlab.rxcode.state.GroupFlowcyClient
import app.rxlab.rxcode.state.SandboxEvent
import app.rxlab.rxcode.state.SandboxFile
import app.rxlab.rxcode.state.SandboxPage
import app.rxlab.rxcode.state.SandboxSession
import app.rxlab.rxcode.ui.util.HapticEvent
import app.rxlab.rxcode.ui.util.rememberHaptics
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.io.IOException
import java.text.NumberFormat
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle

private enum class Filter { All, Active, Succeeded, Failed, Terminated }

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SandboxListScreen(account: GroupFlowcyClient, api: FlowcySandboxClient, nav: AutopilotNav) {
    val signedIn by account.signedIn.collectAsState()
    val signInError by account.error.collectAsState()
    val scope = rememberCoroutineScope()
    val haptics = rememberHaptics()
    var restoring by remember { mutableStateOf(true) }
    var filter by remember { mutableStateOf(Filter.All) }
    var refresh by remember { mutableIntStateOf(0) }
    var pages by remember { mutableIntStateOf(0) }
    var sessions by remember { mutableStateOf(emptyList<SandboxSession>()) }
    var summary by remember { mutableStateOf<SandboxPage.Summary?>(null) }
    var cursor by remember { mutableStateOf<String?>(null) }
    var loading by remember { mutableStateOf(false) }
    var paging by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }

    LaunchedEffect(account) {
        try {
            account.restore()
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            error = e.localizedMessage ?: "Could not restore Flowcy sign-in."
        } finally {
            restoring = false
        }
    }

    LaunchedEffect(signedIn, filter, refresh, pages) {
        if (!signedIn) {
            sessions = emptyList()
            summary = null
            cursor = null
            return@LaunchedEffect
        }
        val next = if (pages == 0) null else cursor
        loading = next == null
        paging = next != null
        error = null
        try {
            val page = api.list(filter.name.lowercase(), next)
            sessions = (if (next == null) page.items else sessions + page.items).distinctBy { it.id }
            summary = page.summary
            cursor = page.pagination.nextCursor?.takeIf { page.pagination.hasMore && it != next }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            error = e.localizedMessage ?: "Could not load sandboxes."
        } finally {
            loading = false
            paging = false
        }
    }

    fun reload() {
        haptics.play(HapticEvent.LightTap)
        pages = 0
        refresh++
    }

    AutopilotScaffold(title = "Sandboxes", onBack = nav::pop) { modifier ->
        if (restoring) {
            Box(modifier.fillMaxSize(), contentAlignment = Alignment.Center) { CircularProgressIndicator() }
            return@AutopilotScaffold
        }
        if (!signedIn) {
            Column(
                modifier.fillMaxSize().padding(24.dp),
                verticalArrangement = Arrangement.Center,
                horizontalAlignment = Alignment.CenterHorizontally,
            ) {
                Text("Sign in to Flowcy to view sandboxes.")
                Button(onClick = {
                    haptics.play(HapticEvent.LightTap)
                    scope.launch {
                        try {
                            account.signIn()
                        } catch (e: CancellationException) {
                            throw e
                        } catch (e: Exception) {
                            error = e.localizedMessage ?: "Could not open Flowcy sign-in."
                        }
                    }
                }) { Text("Sign In") }
                (error ?: signInError)?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            }
            return@AutopilotScaffold
        }
        Column(modifier.fillMaxSize()) {
            Row(
                Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Column(Modifier.weight(1f)) {
                    summary?.let {
                        Text("${it.active} active", style = MaterialTheme.typography.titleMedium)
                        it.scaleToZeroEnabled?.let { enabled ->
                            Text(if (enabled) "Scale to zero enabled" else "Scale to zero disabled",
                                style = MaterialTheme.typography.bodySmall)
                        }
                    }
                }
                summary?.activeProvider?.let { SandboxBadge(provider(it)) }
                TextButton(onClick = ::reload, enabled = !loading) { Text("Refresh") }
            }
            Row(
                Modifier.horizontalScroll(rememberScrollState()).padding(horizontal = 16.dp),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Filter.entries.forEach { option ->
                    FilterChip(selected = filter == option, label = { Text(option.name) }, onClick = {
                        if (filter != option) {
                            haptics.play(HapticEvent.Selection)
                            sessions = emptyList()
                            cursor = null
                            pages = 0
                            filter = option
                        }
                    })
                }
            }
            HorizontalDivider()
            PullToRefreshBox(isRefreshing = loading, onRefresh = ::reload, modifier = Modifier.fillMaxSize()) {
                LazyColumn(Modifier.fillMaxSize()) {
                    items(sessions, key = { it.id }) { session ->
                        ListItem(
                            headlineContent = { Text(session.displayTitle) },
                            supportingContent = {
                                Text(listOfNotNull(session.agentName, provider(session.provider), date(session.createdAt))
                                    .joinToString(" · "))
                            },
                            trailingContent = { SandboxBadge(label(session.status)) },
                            modifier = Modifier.clickable {
                                haptics.play(HapticEvent.LightTap)
                                nav.push(AutopilotRoute.Sandbox(session.id))
                            },
                        )
                    }
                    error?.let { item { Text(it, Modifier.padding(16.dp), color = MaterialTheme.colorScheme.error) } }
                    if (cursor != null) {
                        item {
                            TextButton(enabled = !paging && !loading, onClick = {
                                haptics.play(HapticEvent.LightTap)
                                pages++
                            }) { Text(if (paging) "Loading…" else "Load More") }
                        }
                    }
                    if (sessions.isEmpty() && !loading && error == null) {
                        item {
                            Box(Modifier.fillParentMaxSize(), contentAlignment = Alignment.Center) {
                                Text("No sandboxes match this filter.")
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
internal fun SandboxDetailScreen(api: FlowcySandboxClient, id: String, onBack: () -> Unit) {
    val scope = rememberCoroutineScope()
    val haptics = rememberHaptics()
    val context = LocalContext.current
    val uri = LocalUriHandler.current
    val logs = remember(id) { mutableStateListOf<SandboxEvent.Log>() }
    var session by remember(id) { mutableStateOf<SandboxSession?>(null) }
    var files by remember(id) { mutableStateOf(emptyList<SandboxFile>()) }
    var attempt by remember(id) { mutableIntStateOf(0) }
    var live by remember(id) { mutableStateOf(false) }
    var autoScroll by remember(id) { mutableStateOf(true) }
    var confirming by remember(id) { mutableStateOf(false) }
    var action by remember(id) { mutableStateOf<String?>(null) }
    var error by remember(id) { mutableStateOf<String?>(null) }
    var actionError by remember(id) { mutableStateOf<String?>(null) }

    suspend fun refresh() {
        val detail = api.detail(id)
        session = detail.session
        files = detail.outputFiles
        val known = logs.mapTo(mutableSetOf()) { it.seq }
        if (logs.addAll(detail.logs.filter { known.add(it.seq) })) logs.sortBy { it.seq }
    }

    LaunchedEffect(id, attempt) {
        error = null
        live = false
        try {
            refresh()
            if (session?.isActive != true && logs.size < 2000) return@LaunchedEffect
            var retries = 0
            while (true) {
                val after = logs.lastOrNull()?.seq ?: 0
                try {
                    live = session?.isActive == true
                    api.logs(id, after).collect { event ->
                        when (event) {
                            is SandboxEvent.Log -> if (event.seq > (logs.lastOrNull()?.seq ?: 0)) logs.add(event)
                            is SandboxEvent.Status -> {
                                session = session?.takeIf { it.isActive }?.copy(
                                    status = event.status, exitCode = event.exitCode, durationMs = event.durationMs,
                                    error = event.error, finishedAt = event.finishedAt, terminatedAt = event.terminatedAt,
                                ) ?: session
                            }
                            is SandboxEvent.Done -> session = session?.copy(status = event.status)
                        }
                    }
                    if (session?.isActive == true) throw IOException("The live log connection closed.")
                    if (logs.lastOrNull()?.seq == after || logs.isEmpty()) {
                        refresh()
                        break
                    }
                    retries = 0
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Exception) {
                    live = false
                    if (retries == 3) throw e
                    delay(1000L shl retries++)
                }
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            error = e.localizedMessage ?: "Could not load sandbox."
        } finally {
            live = false
        }
    }

    fun perform(message: String, work: suspend () -> Unit) {
        if (action != null) return
        action = message
        scope.launch {
            try {
                work()
                haptics.play(HapticEvent.LightTap)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                actionError = e.localizedMessage ?: "The action could not be completed."
                haptics.play(HapticEvent.HeavyImpact)
            } finally {
                action = null
            }
        }
    }

    BackHandler(enabled = action != null) {}
    AutopilotScaffold(title = session?.displayTitle ?: "Sandbox", onBack = { if (action == null) onBack() }) { modifier ->
        Box(modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
            val current = session
            if (current == null && error == null) {
                CircularProgressIndicator()
            } else if (current == null) {
                Column(horizontalAlignment = Alignment.CenterHorizontally) {
                    Text(error.orEmpty(), Modifier.padding(16.dp))
                    TextButton(onClick = { haptics.play(HapticEvent.LightTap); attempt++ }) { Text("Retry") }
                }
            } else {
                LazyColumn(
                    Modifier.fillMaxSize(), contentPadding = PaddingValues(16.dp),
                    verticalArrangement = Arrangement.spacedBy(16.dp),
                ) {
                    item {
                        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            SandboxBadge(label(current.status))
                            SandboxBadge(provider(current.provider))
                            Spacer(Modifier.weight(1f))
                            if (current.isActive) {
                                TextButton(onClick = {
                                    haptics.play(HapticEvent.LightTap)
                                    confirming = true
                                }) { Text("Terminate", color = MaterialTheme.colorScheme.error) }
                            }
                        }
                        SandboxMetadata(current)
                    }
                    item {
                        Text("Exported Files", style = MaterialTheme.typography.titleMedium)
                        if (files.isEmpty()) Text("No exported files")
                        files.forEach { file ->
                            ListItem(
                                headlineContent = { Text(file.filename) },
                                supportingContent = {
                                    Text(listOfNotNull(file.sizeBytes?.let { Formatter.formatShortFileSize(context, it) },
                                        file.contentType, label(file.status)).joinToString(" · "))
                                },
                                trailingContent = {
                                    if (file.status == "uploaded") {
                                        TextButton(onClick = {
                                            haptics.play(HapticEvent.LightTap)
                                            perform("Preparing download…") { uri.openUri(api.download(file.id)) }
                                        }) { Text("Download") }
                                    }
                                },
                            )
                        }
                    }
                    item {
                        SandboxTerminal(
                            logs, current, live, autoScroll,
                            onScroll = { haptics.play(HapticEvent.Selection); autoScroll = it },
                            onCopy = {
                                val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                                clipboard.setPrimaryClip(ClipData.newPlainText("Sandbox logs", logText(logs, current)))
                                haptics.play(HapticEvent.LightTap)
                            },
                        )
                        error?.let {
                            Text(it, color = MaterialTheme.colorScheme.error)
                            TextButton(onClick = { haptics.play(HapticEvent.LightTap); attempt++ }) { Text("Retry") }
                        }
                    }
                }
            }
            action?.let {
                Box(
                    Modifier.fillMaxSize().background(Color.Black.copy(alpha = 0.32f)).clickable(
                        interactionSource = null, indication = null, onClick = {},
                    ),
                    contentAlignment = Alignment.Center,
                ) {
                    ElevatedCard {
                        Row(Modifier.padding(20.dp), verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(16.dp)) {
                            CircularProgressIndicator(Modifier.size(24.dp), strokeWidth = 2.dp)
                            Text(it)
                        }
                    }
                }
            }
        }
    }
    if (confirming) {
        AlertDialog(
            onDismissRequest = { confirming = false },
            title = { Text("Terminate Sandbox?") },
            text = { Text("This stops the running sandbox and any work in progress.") },
            confirmButton = {
                TextButton(onClick = {
                    confirming = false
                    haptics.play(HapticEvent.HeavyImpact)
                    perform("Terminating sandbox…") {
                        session = api.terminate(id)
                        attempt++
                    }
                }) { Text("Terminate", color = MaterialTheme.colorScheme.error) }
            },
            dismissButton = { TextButton(onClick = { confirming = false }) { Text("Cancel") } },
        )
    }
    actionError?.let {
        AlertDialog(
            onDismissRequest = { actionError = null },
            title = { Text("Sandbox Action Failed") },
            text = { Text(it) },
            confirmButton = { TextButton(onClick = { actionError = null }) { Text("OK") } },
        )
    }
}

@Composable
private fun SandboxMetadata(session: SandboxSession) {
    val fields = listOf(
        "Session" to session.id, "Agent" to (session.agentName ?: session.agentId),
        "Source" to label(session.source), "Runtime" to session.runtime, "Image" to session.image,
        "Provider ID" to session.externalSandboxId, "Conversation" to session.conversationId,
        "Started" to date(session.createdAt), "Last Activity" to session.lastActivityAt?.let(::date),
        "Finished" to session.finishedAt?.let(::date), "Terminated" to session.terminatedAt?.let(::date),
        "Duration" to session.durationMs?.let { "$it ms" }, "Timeout" to session.timeoutMs?.let { "$it ms" },
        "Idle Timeout" to session.idleTimeoutMs?.let { "$it ms" }, "Exit Code" to session.exitCode?.toString(),
        "Estimated Cost" to session.estimatedCostUsd?.let {
            NumberFormat.getCurrencyInstance(java.util.Locale.US).apply { maximumFractionDigits = 6 }.format(it)
        },
    )
    SelectionContainer {
        Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
            fields.forEach { (name, value) ->
                if (!value.isNullOrEmpty()) Text("$name · $value", style = MaterialTheme.typography.bodySmall)
            }
            if (session.command.isNotEmpty()) {
                Text("Command", style = MaterialTheme.typography.titleSmall)
                Text(session.command, fontFamily = FontFamily.Monospace)
            }
            session.error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
        }
    }
}

@Composable
private fun SandboxTerminal(
    logs: List<SandboxEvent.Log>, session: SandboxSession, live: Boolean, autoScroll: Boolean,
    onScroll: (Boolean) -> Unit, onCopy: () -> Unit,
) {
    val state = rememberLazyListState()
    LaunchedEffect(logs.size, autoScroll) {
        if (autoScroll && logs.isNotEmpty()) state.scrollToItem(logs.lastIndex)
    }
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
        Text("Logs", style = MaterialTheme.typography.titleMedium)
        if (live) SandboxBadge("Live")
        Spacer(Modifier.weight(1f))
        Text("Auto-scroll", style = MaterialTheme.typography.labelMedium)
        Switch(checked = autoScroll, onCheckedChange = onScroll)
        TextButton(onClick = onCopy, enabled = logs.isNotEmpty() || !session.stdout.isNullOrEmpty() ||
            !session.stderr.isNullOrEmpty()) { Text("Copy") }
    }
    SelectionContainer {
        LazyColumn(
            Modifier.fillMaxWidth().height(300.dp).background(Color(0xFF121820), MaterialTheme.shapes.medium),
            state = state, contentPadding = PaddingValues(12.dp),
        ) {
            if (logs.isEmpty()) {
                item {
                    session.stdout?.takeIf { it.isNotEmpty() }?.let { LogLine("stdout", it) }
                    session.stderr?.takeIf { it.isNotEmpty() }?.let { LogLine("stderr", it) }
                    if (session.stdout.isNullOrEmpty() && session.stderr.isNullOrEmpty()) {
                        Text(if (session.isActive) "Waiting for logs" else "No logs recorded", color = Color.LightGray)
                    }
                }
            }
            items(logs, key = { it.seq }) { LogLine(it.stream, it.text) }
        }
    }
}

@Composable
private fun LogLine(stream: String, text: String) {
    val color = when (stream) { "stderr" -> Color(0xFFFFB26B); "system" -> Color(0xFF80DEEA); else -> Color.White }
    Text("[$stream] $text", color = color, fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.bodySmall)
}

@Composable
private fun SandboxBadge(text: String) {
    Surface(shape = MaterialTheme.shapes.extraLarge, color = MaterialTheme.colorScheme.secondaryContainer) {
        Text(text, Modifier.padding(horizontal = 8.dp, vertical = 4.dp), style = MaterialTheme.typography.labelSmall)
    }
}

private fun logText(logs: List<SandboxEvent.Log>, session: SandboxSession) =
    if (logs.isNotEmpty()) logs.joinToString("\n") { "[${it.stream}] ${it.text}" }
    else listOfNotNull(session.stdout?.let { "[stdout] $it" }, session.stderr?.let { "[stderr] $it" }).joinToString("\n")

private val SandboxSession.displayTitle get() = title?.takeIf { it.isNotBlank() } ?: label(source)
private fun label(value: String) = value.split('_').joinToString(" ") { it.replaceFirstChar(Char::uppercaseChar) }
private fun provider(value: String) = when (value) { "opensandbox" -> "OpenSandbox"; "vercel" -> "Vercel"; else -> label(value) }
private fun date(value: String): String = runCatching {
    DateTimeFormatter.ofLocalizedDateTime(FormatStyle.SHORT).withZone(ZoneId.systemDefault()).format(Instant.parse(value))
}.getOrDefault(value)
