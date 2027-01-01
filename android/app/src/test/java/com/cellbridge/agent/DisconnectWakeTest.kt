package com.cellbridge.agent

import com.cellbridge.agent.service.DisconnectWake
import java.time.Instant
import java.time.ZoneOffset
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DisconnectWakeTest {
    private val end = Instant.parse("2027-01-01T12:07:40.374Z").toEpochMilli()
    private val wake = """01-01 12:07:40.392 085 c4480008 screenwake=1000:"oplusTelecomPokeUserActivity"
        mLastWakeTime=35635096 (900 ms ago)
        lastUserActivityTime=35635221 (775 ms ago)"""
    private fun allow(s: String, time: Long = end) =
        DisconnectWake.confirmed(s, time, end + 918, 35635996, ZoneOffset.UTC)

    @Test fun restoresOnlyRecentTelecomWake() {
        assertTrue(allow(wake))
        assertFalse(allow(wake.replace("oplusTelecomPokeUserActivity", "android.policy:POWER")))
        assertFalse(allow(wake.replace("12:07:40", "12:05:40")))
        assertFalse(allow(wake.replace("35635221", "35635930")))
        assertFalse(allow(wake + "\nscreenwake=1000:other"))
        assertFalse(allow(wake, end - 4000))
        assertFalse(allow(""))
    }
}
