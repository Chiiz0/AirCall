package com.cellbridge.agent

import com.cellbridge.agent.audio.TelephonyRxRecovery
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class TelephonyRxRecoveryTest {
    private val rx = TelephonyRxRecovery().apply { opened(1_000L) }

    @Test
    fun deadObjectImmediatelyRequestsRxReplacement() {
        assertTrue(rx.shouldReopen(deadObject = true, nowMs = 1_001L))
        assertEquals(1, rx.consecutiveErrors)
    }

    @Test
    fun transientErrorsResetOnlyAfterACompleteFrame() {
        repeat(49) { assertFalse(rx.shouldReopen(false, 1_000L + it * 5)) }
        rx.frameReceived(1_250L)
        assertEquals(0, rx.consecutiveErrors)
        repeat(49) { assertFalse(rx.shouldReopen(false, 1_250L + it * 5)) }
        assertTrue(rx.shouldReopen(false, 1_500L))
    }

    @Test
    fun silenceIsProgressButABlockedReadTimesOut() {
        var now = 1_000L
        repeat(5_000) {
            now += 20L
            assertFalse(rx.stalled(now))
            rx.frameReceived(now) // No energy check. Silence is still a valid frame.
        }
        assertFalse(rx.stalled(now + 2_499L))
        assertTrue(rx.stalled(now + 2_500L))
        assertTrue(rx.shouldReopen(false, now + 2_500L))
        rx.opened(now + 2_550L)
        assertFalse(rx.stalled(now + 2_551L))
    }

    @Test
    fun failedReopensBackOffUntilReceivingData() {
        val delays = listOf(50L, 100L, 200L, 400L, 800L, 1_600L, 2_000L, 2_000L)
        for (delay in delays) {
            assertEquals(delay, rx.nextRetryDelayMs())
            rx.opened(1_500L)
            assertTrue(rx.shouldReopen(true, 1_510L))
        }
        repeat(100) { assertEquals(2_000L, rx.nextRetryDelayMs()) }
        rx.frameReceived(2_000L)
        assertEquals(50L, rx.nextRetryDelayMs())
    }
}
