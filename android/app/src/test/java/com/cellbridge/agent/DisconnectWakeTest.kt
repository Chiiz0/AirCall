package com.cellbridge.agent

import com.cellbridge.agent.service.DisconnectWake
import com.cellbridge.agent.service.DisconnectWake.Check
import com.cellbridge.agent.service.DisconnectWatch
import java.time.Instant
import java.time.ZoneOffset
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class DisconnectWakeTest {
    private val end = Instant.parse("2027-01-01T12:07:40.374Z").toEpochMilli()
    private val wake = """01-01 12:07:40.392 085 c4480008 screenwake=1000:"oplusTelecomPokeUserActivity"
        mLastWakeTime=35635096 (900 ms ago)
        lastUserActivityTime=35635221 (775 ms ago)"""
    private fun inspect(s: String, time: Long = end) =
        DisconnectWake.inspect(s, time, end + 918, 35635996, ZoneOffset.UTC)

    @Test fun restoresOnlyRecentTelecomWake() {
        assertEquals(Check.READY, inspect(wake))
        assertEquals(Check.UNKNOWN_WAKE, inspect(wake.replace("oplusTelecomPokeUserActivity", "android.policy:POWER")))
        assertEquals(Check.CLOCK_MISMATCH, inspect(wake.replace("12:07:40", "12:05:40")))
        assertEquals(Check.USER_ACTIVITY, inspect(wake.replace("35635221", "35635930")))
        assertEquals(Check.UNKNOWN_WAKE, inspect(wake + "\nscreenwake=1000:other"))
        assertEquals(Check.EXPIRED, inspect(wake, end - 4000))
        assertEquals(Check.UNKNOWN_WAKE, inspect(""))
    }

    @Test fun waitOnlyForTransientStates() {
        val recent = wake.replace("35635221", "35635130")
        assertEquals(Check.JUST_WOKE, DisconnectWake.inspect(recent, end, end + 70, 35635148, ZoneOffset.UTC))
        assertEquals(Check.READY, inspect(recent))
        assertEquals(setOf(Check.DRAINING, Check.SCREEN_OFF, Check.JUST_WOKE), Check.entries.filter { it.retry }.toSet())
    }

    @Test fun onlyMatchingRemovalCanClaimOnceAndNextCallOrStopCancels() {
        val watch = DisconnectWatch()
        watch.arm("first")
        assertNull(watch.take("other"))
        val token = requireNotNull(watch.take("first"))
        assertTrue(watch.current(token))
        assertNull(watch.take("first"))
        watch.arm("next")
        assertFalse(watch.current(token))
        assertNull(watch.take("first"))
        val next = requireNotNull(watch.take("next"))
        watch.arm(null)
        assertFalse(watch.current(next))
        assertNull(watch.take("incoming"))
    }

    @Test fun batteryHistoryFilterKeepsLateMarkerAndSleepRechecksBothClocks() {
        val history = wake.substringBefore("screenwake=") + "wake_lock=" + "x".repeat(160) +
            " screenwake=" + wake.substringAfter("screenwake=")
        val power = wake.substringAfter('\n')
        // Substitute only local shell fixtures. No actual device commands.
        fun shell(command: String, snapshot: String = power): Pair<Int, String> {
            val script = command.replace("dumpsys batterystats --history", "echo '${history.substringBefore('\n')}'")
                .replace("dumpsys power", "echo '$snapshot'")
                .replace("cmd input keyevent KEYCODE_SLEEP", "echo accepted")
            val p = ProcessBuilder("sh", "-c", script).start()
            val stdout = p.inputStream.bufferedReader().use { it.readText().trim() }
            return p.waitFor() to stdout
        }
        val evidence = shell(DisconnectWake.EVIDENCE).second
        assertEquals(Check.READY, inspect(evidence))
        assertFalse(evidence.contains("wake_lock"))
        val sleep = DisconnectWake.sleepCommand(evidence)
        assertEquals(0 to "accepted", shell(sleep))
        assertEquals("", shell(sleep, power.replace("35635096", "35635097")).second)
        assertEquals("", shell(sleep, power.replace("35635221", "35635222")).second)
    }
}
