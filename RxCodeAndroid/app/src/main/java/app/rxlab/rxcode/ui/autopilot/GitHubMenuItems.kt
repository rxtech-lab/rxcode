package app.rxlab.rxcode.ui.autopilot

import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.OpenInNew
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.platform.LocalUriHandler
import app.rxlab.rxcode.ui.util.GitHubLinks
import app.rxlab.rxcode.ui.util.HapticEvent
import app.rxlab.rxcode.ui.util.rememberHaptics

@Composable
internal fun GitHubMenuItems(links: GitHubLinks?, dismiss: () -> Unit) {
    if (links == null) return
    val haptics = rememberHaptics()
    val handler = LocalUriHandler.current
    fun open(url: String) {
        dismiss()
        haptics.play(HapticEvent.LightTap)
        handler.openUri(url)
    }
    DropdownMenuItem(
        text = { Text("Open on GitHub") },
        leadingIcon = { Icon(Icons.AutoMirrored.Outlined.OpenInNew, contentDescription = null) },
        onClick = { open(links.repository) },
    )
    val title = when {
        links.number == null -> "Pull Requests"
        links.isProjectFallback -> "Open Project PR #${links.number}"
        else -> "Open PR #${links.number}"
    }
    DropdownMenuItem(
        text = { Text(title) },
        leadingIcon = { Icon(Icons.AutoMirrored.Outlined.OpenInNew, contentDescription = null) },
        onClick = { open(links.pullRequests) },
    )
    HorizontalDivider()
}
