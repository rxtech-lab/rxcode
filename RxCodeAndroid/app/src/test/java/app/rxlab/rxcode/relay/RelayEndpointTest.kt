package app.rxlab.rxcode.relay

import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Test

class RelayEndpointTest {
    @Test fun usesServerRegion() {
        assertEquals("United States (us-east-1) · 40 ms",
            RelayEndpoint.summary("""{"ok":true,"region":"us-east-1"}""", 40))
    }

    @Test fun keepsLegacyTiming() {
        assertEquals("Region unavailable · <1 ms", RelayEndpoint.summary("""{"ok":true}""", 0))
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsUnhealthyResults() {
        RelayEndpoint.summary("""{"ok":false,"region":"Singapore"}""", 12)
    }

    @Test fun invalidEndpointHasNoTiming() = runBlocking {
        assertEquals("Region unavailable · Latency unavailable", RelayEndpoint.check("file:///local"))
    }
}
