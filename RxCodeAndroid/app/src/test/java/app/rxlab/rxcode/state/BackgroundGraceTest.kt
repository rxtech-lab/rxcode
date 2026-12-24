package app.rxlab.rxcode.state

import app.rxlab.rxcode.relay.RelayClient.ConnectionState
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class BackgroundGraceTest {
    private fun needsReconnect(awayMs: Long, state: ConnectionState) =
        BackgroundGrace.needsReconnect(backgroundedAtMs = 1_000, nowMs = 1_000 + awayMs, state = state)

    @Test
    fun quickReturnKeepsLiveConnection() {
        assertFalse(needsReconnect(5_000, ConnectionState.CONNECTED))
        assertFalse(needsReconnect(5_000, ConnectionState.CONNECTING))
    }

    @Test
    fun longAbsenceRebuildsEvenWhenSocketLooksConnected() {
        assertTrue(needsReconnect(BackgroundGrace.DURATION_MS, ConnectionState.CONNECTED))
    }

    @Test
    fun droppedConnectionSkipsRetryBackoff() {
        assertTrue(needsReconnect(1_000, ConnectionState.RECONNECTING))
        assertTrue(needsReconnect(1_000, ConnectionState.DISCONNECTED))
    }
}
