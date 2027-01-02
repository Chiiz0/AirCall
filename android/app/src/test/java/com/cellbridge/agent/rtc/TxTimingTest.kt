package com.cellbridge.agent.rtc

import org.junit.Assert.*
import org.junit.Test

class TxTimingTest {
    private val windows = TxWindows(0L)
    private val track = Any()
    private fun sample(ms: Long, count: Int?, event: CallEvent = CallEvent.TX, id: Any = track) =
        windows.sample(ms * 1_000_000L, TxReading(id, 16_000, count), event)

    @Test fun preAnswerUnderrunsAreNeverCreditedToStartupAndFinalWindowIsKept() {
        assertNull(sample(100, 3).delta)
        val baseline = sample(500, 5, CallEvent.ACTIVE)
        assertEquals(TxWindow.Stage.BEFORE_ACTIVE, baseline.stage)
        assertEquals(2, baseline.delta)
        val first = sample(1500, 6)
        assertEquals(TxWindow.Stage.STARTUP, first.stage)
        assertEquals(1, first.delta)
        assertEquals(1, first.trackEpoch)
        assertEquals(1000L, first.activeMs)
        sample(3500, 6)
        val ongoing = sample(4500, 6)
        assertEquals(TxWindow.Stage.ACTIVE, ongoing.stage)
        assertEquals(0, ongoing.delta)
        val end = sample(4700, 8, CallEvent.END)
        assertEquals(2, end.delta)
        assertEquals(200L, end.windowMs)
        assertNull(windows.timing)
        val row = CallRecord.encode(4700, "abc", CallEvent.END, "ended", null, null, end)
        assertTrue(row.contains("\"tx_underrun_delta\":2"))
        assertTrue(row.contains("\"stage\":\"active\""))
        assertFalse(row.contains(track.toString()))
    }

    @Test fun deferredTxAndReplacementUseTheirOwnCountersAndMissingIsNotZero() {
        windows.sample(0, null, CallEvent.ACTIVE)
        val startup = sample(500, 2)
        assertEquals(2, startup.delta)
        val replacement = Any()
        val other = sample(1000, 1, id = replacement)
        assertEquals(1, other.delta)
        assertEquals(2, other.trackEpoch)
        assertNull(sample(1500, 0, id = replacement).delta)
        assertNull(sample(1700, null, id = replacement).delta)
        assertNull(sample(1900, 5, id = replacement).delta)
        assertEquals(1, sample(2100, 6, id = replacement).delta)
    }

    @Test fun cadenceCrossesNormalWindowsButNeverAHold() {
        sample(0, 0, CallEvent.ACTIVE)
        val pulses = windows.timing!!
        pulses.writes.mark(0)
        pulses.writes.mark(20_000_000)
        assertEquals(TxTiming.Interval(2, 20), sample(30, 0).writes)
        pulses.writes.mark(80_000_000)
        val held = sample(90, 0, CallEvent.HELD)
        assertEquals(TxTiming.Interval(1, 60), held.writes)
        assertNull(windows.timing)
        val resume = sample(5000, 3, CallEvent.ACTIVE)
        assertEquals(TxWindow.Stage.HELD, resume.stage)
        assertEquals(3, resume.delta)
        assertNull(resume.writes)
        pulses.writes.mark(5_001_000_000)
        windows.timing!!.writes.mark(5_010_000_000)
        val final = sample(5020, 4, CallEvent.END)
        assertEquals(TxWindow.Stage.STARTUP, final.stage)
        assertEquals(TxTiming.Interval(1, null), final.writes)
        assertEquals(1, final.delta)
    }
}
