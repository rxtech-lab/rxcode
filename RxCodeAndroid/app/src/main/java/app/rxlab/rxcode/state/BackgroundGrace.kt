package app.rxlab.rxcode.state

import app.rxlab.rxcode.relay.RelayClient.ConnectionState

/**
 * Keeps the desktop connection open for a short while after the app leaves the
 * screen, so a quick app switch does not force a reconnect.
 */
internal object BackgroundGrace {
    const val DURATION_MS = 30_000L

    /**
     * Whether a connection held since [backgroundedAtMs] must be rebuilt.
     * Android may freeze a background process, which delays the scheduled
     * disconnect and can leave a dead socket that still looks connected.
     */
    fun needsReconnect(backgroundedAtMs: Long, nowMs: Long, state: ConnectionState): Boolean =
        nowMs - backgroundedAtMs >= DURATION_MS ||
            state == ConnectionState.DISCONNECTED ||
            state == ConnectionState.RECONNECTING
}
