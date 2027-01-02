package com.cellbridge.agent

import com.cellbridge.agent.service.TelecomWake
import com.cellbridge.agent.service.TelecomWake.Check
import com.cellbridge.agent.service.CallDisplayWatch
import com.cellbridge.agent.service.DisplayShell
import java.time.Instant
import java.time.ZoneOffset
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class TelecomWakeTest {
    private val end = Instant.parse("2027-01-01T12:07:40.374Z").toEpochMilli()
    private val wake = """01-01 12:07:40.392 085 c4480008 screenwake=1000:"oplusTelecomPokeUserActivity"
        mLastWakeTime=35635096 (900 ms ago)
        lastUserActivityTime=35635221 (775 ms ago)"""
    private fun inspect(s: String, time: Long = end) =
        TelecomWake.inspect(s, time, end + 918, 35635996, ZoneOffset.UTC)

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
        assertEquals(Check.JUST_WOKE, TelecomWake.inspect(recent, end, end + 70, 35635148, ZoneOffset.UTC))
        assertEquals(Check.READY, inspect(recent))
        assertEquals(setOf(Check.DRAINING, Check.SCREEN_OFF, Check.JUST_WOKE), Check.entries.filter { it.retry }.toSet())
    }

    @Test fun onlyMatchingRemovalCanClaimOnceAndNextCallOrStopCancels() {
        val watch = CallDisplayWatch()
        watch.arm("first")
        assertNull(watch.remove("other"))
        val token = requireNotNull(watch.remove("first"))
        assertTrue(watch.current(token))
        assertNull(watch.remove("first"))
        watch.arm("next")
        assertFalse(watch.current(token))
        assertNull(watch.remove("first"))
        val next = requireNotNull(watch.remove("next"))
        watch.arm(null)
        assertFalse(watch.current(next))
        assertNull(watch.remove("incoming"))
    }

    @Test fun eachInboundEdgeIsClaimedOnceAndRemovalCancelsAnswer() {
        val watch = CallDisplayWatch()
        watch.arm("incoming", outbound = false)
        assertNull(watch.answer("unrelated"))
        val answer = requireNotNull(watch.answer("incoming"))
        assertNull(watch.answer("incoming"))
        assertNull(watch.remove("waiting"))
        assertTrue(watch.current(answer))
        val removal = requireNotNull(watch.remove("incoming"))
        assertFalse(watch.current(answer))
        assertNull(watch.answer("incoming"))
        assertNull(watch.remove("incoming"))
        watch.arm("outgoing")
        assertFalse(watch.current(removal))
        assertNull(watch.answer("outgoing"))
        assertTrue(watch.remove("outgoing") != null)
    }

    @Test fun systemServerEvidenceNeedsExactUidWakeTimeAndReason() {
        val epoch = (end + 18) / 1000
        val raw = """$epoch.392  1000  3128  4159 I PowerManagerService: Waking up from Asleep (uid=1000, reason=WAKE_REASON_APPLICATION, details=oplusTelecomPokeUserActivity)...
            $epoch.393  1000  3128  4159 D OplusPowerManagerServiceFeature: onWakeFullnessChanged: wakefulness=1, reason=2, eventTime=35635096, plugType=2, details=oplusTelecomPokeUserActivity
            mLastWakeTime=35635096 (900 ms ago)
            lastUserActivityTime=35635221 (775 ms ago)"""
        assertEquals(Check.READY, inspect(raw))
        assertEquals(Check.CLOCK_MISMATCH, inspect(raw.replace("eventTime=35635096", "eventTime=35635095")))
        assertEquals(Check.CLOCK_MISMATCH, inspect(raw.replace(".392", ".002")))
        assertEquals(Check.UNKNOWN_WAKE, inspect(raw.replace("uid=1000", "uid=10246")))
        assertEquals(Check.UNKNOWN_WAKE, inspect(raw.replace("  1000 ", "  1012 ")))
        assertEquals(Check.UNKNOWN_WAKE, inspect(raw.replace("oplusTelecomPokeUserActivity","android.policy:POWER")))
        assertEquals(Check.UNKNOWN_WAKE, inspect(raw.substringAfter('\n')))
        assertEquals(Check.USER_ACTIVITY, inspect(raw.replace("35635221","35635600")))
        assertEquals(Check.CLOCK_MISMATCH, inspect(wake.replace("40.392", "40.015")))
    }

    @Test fun batteryHistoryFilterKeepsLateMarkerAndSleepRechecksBothClocks() {
        val history = wake.substringBefore("screenwake=") + "wake_lock=" + "x".repeat(160) +
            " screenwake=" + wake.substringAfter("screenwake=")
        val power = wake.substringAfter('\n')
        // Substitute only local shell fixtures. No actual device commands.
        fun shell(command: String, snapshot: String = power): Pair<Int, String> {
            val script = command.replace("dumpsys batterystats --history", "echo '${history.substringBefore('\n')}'")
                .replace("dumpsys power", "echo '$snapshot'")
                .replace("read -r up rest < /proc/uptime", "up=123.45")
                .replace("cmd power sleep", "echo accepted")
            val p = ProcessBuilder("sh", "-c", script).start()
            val stdout = p.inputStream.bufferedReader().use { it.readText().trim() }
            return p.waitFor() to stdout
        }
        val evidence = shell(TelecomWake.EVIDENCE).second
        assertEquals(Check.READY, inspect(evidence))
        assertFalse(evidence.contains("wake_lock"))
        val sample = requireNotNull(TelecomWake.sample(evidence))
        val sleep = TelecomWake.sleepCommand(sample, 123_460)
        assertEquals(0 to "accepted", shell(sleep))
        assertEquals("", shell(TelecomWake.sleepCommand(sample, 123_450)).second)
        assertEquals("", shell(sleep, power.replace("35635096", "35635097")).second)
        assertEquals("", shell(sleep, power.replace("35635096", "356350960")).second)
        val changed = shell(sleep, power.replace("35635221", "35635271")).second
        assertTrue(changed.startsWith(TelecomWake.CHANGED))
        assertFalse(changed.contains("accepted"))
        val next = requireNotNull(TelecomWake.sample(changed))
        assertTrue(sample.delayedActivity(next))
        assertEquals(0 to "accepted", shell(TelecomWake.sleepCommand(next, 123_460), changed))
    }

    @Test fun onlyDelayedActivityWithinSameTelecomWakeIsEligibleForRecheck() {
        val initial = TelecomWake.Sample(1000, 1000)
        assertTrue(initial.delayedActivity(TelecomWake.Sample(1000, 1175)))
        assertTrue(initial.delayedActivity(TelecomWake.Sample(1000, 1200)))
        assertFalse(initial.delayedActivity(TelecomWake.Sample(1000, 1201)))
        assertFalse(initial.delayedActivity(TelecomWake.Sample(1001, 1175)))
        assertFalse(initial.delayedActivity(initial))
        assertFalse(TelecomWake.Sample(1000, 1175).delayedActivity(initial))
    }

    @Test fun shortShellNeedsCompleteSuccessMarkerAndHonorsDeadline() {
        fun read(command: String, expired: Boolean = false): String? {
            val p = ProcessBuilder("sh", "-c", DisplayShell.script(command)).start()
            try {
                val deadline = System.nanoTime() + if (expired) 0L else 2_000_000_000L
                return DisplayShell.read(p, deadline, System::nanoTime)
            } finally {
                if (p.isAlive) p.destroyForcibly()
            }
        }
        assertEquals("first\nsecond", read("echo first; printf second"))
        assertEquals("", read("true"))
        assertNull(read("echo partial; false"))
        assertNull(read("echo partial; exit 0"))
        assertNull(read("echo late", expired = true))
    }
}
