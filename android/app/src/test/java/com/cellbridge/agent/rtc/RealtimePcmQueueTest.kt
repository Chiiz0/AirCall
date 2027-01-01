package com.cellbridge.agent.rtc

import org.junit.Assert.assertEquals
import org.junit.Assert.fail
import org.junit.Test

class RealtimePcmQueueTest {
    private var ns = 0L
    private val queue = RealtimePcmQueue { ns }

    @Test
    fun stalledProducerCannotLeaveStaleAudioToBeReplayed() {
        queue.offer(ns) { fail("stale frame was replayed"); null }
        ns += RealtimePcmQueue.MAX_AGE_NS + 1
        queue.take().run()
        assertEquals(RealtimePcmQueue.Sample(null, 1, null), queue.snapshot())
    }

    @Test
    fun queuePeaksResetButOverflowAndShortWritesAreCumulative() {
        val delivered = mutableListOf<Long>()
        repeat(3) {
            queue.offer(ns) { captured -> delivered.add(captured); captured == 40_000_000L }
            ns += 20_000_000L
        }
        repeat(2) { queue.take().run() }
        assertEquals(listOf(20_000_000L, 40_000_000L), delivered)
        assertEquals(RealtimePcmQueue.Sample(40, 1, 1, writeMaxMs = 0), queue.snapshot())
        assertEquals(RealtimePcmQueue.Sample(null, 1, 1), queue.snapshot())
        queue.offer(ns) { true }
        ns += 4_000_000L
        queue.take().run()
        assertEquals(RealtimePcmQueue.Sample(4, 1, 1, writeMaxMs = 0), queue.snapshot())
    }

    @Test
    fun queuedAndInFlightWritesCannotChargeErrorsToTheNextCall() {
        queue.offer(ns) { fail("old call write was replayed"); null }
        val held = queue.take()
        queue.offer(ns) {
            queue.clear(endSession = true)
            false
        }
        queue.take().run()
        held.run()
        assertEquals(RealtimePcmQueue.Sample(null, null, null), queue.snapshot())
    }

    @Test
    fun slowWritesAreIndependentOfWaitTime() {
        queue.offer(ns) { ns += 256_000_000L; true }
        ns += 3_000_000L
        queue.take().run()
        assertEquals(RealtimePcmQueue.Sample(3, 0, 0, writeMaxMs = 256), queue.snapshot())
        assertEquals(null, queue.snapshot().writeMaxMs)
    }
}
