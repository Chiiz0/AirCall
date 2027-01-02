package com.cellbridge.agent.rtc

import com.cellbridge.agent.audio.CallAudioTap
import com.cellbridge.agent.audio.WavPcmToolkit
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import org.webrtc.AudioTrackSink
import java.nio.ByteBuffer
import java.nio.ByteOrder

class UplinkPcmQueueTest {
    private class Tap(override val sampleRateHz: Int = 48_000) : CallAudioTap {
        override val strategyName = "test"
        override var isRunning = true
        val writes = mutableListOf<ByteArray>()

        override fun start(sampleRateHz: Int, onDownlinkFrame: (ByteArray) -> Unit) = true
        override fun writeUplinkFrame(pcm20ms: ByteArray) = writes.add(pcm20ms)
        override fun stop() { isRunning = false }
    }

    private var tap = Tap()
    private var ns = 0L
    private val queue = UplinkPcmQueue(nowNs = { ns }) { tap }
    private val sink = queue.attach()

    private fun AudioTrackSink.half(value: Int) {
        onData(ByteBuffer.wrap(ByteArray(960) { value.toByte() }), 16, 48_000, 1, 480, 0L)
    }

    @Test
    fun replacedSinkRejectsPartialQueuedDequeuedAndLateAudio() {
        repeat(5) { sink.half(1) }
        assertEquals(2, queue.queuedFrames)
        val inFlight = queue.takeWrite()
        assertSame(sink, queue.detach())
        assertEquals(0, queue.queuedFrames)

        val next = queue.attach()
        inFlight.run()
        sink.half(1)
        next.half(2)
        assertTrue(tap.writes.isEmpty())
        assertEquals(0, queue.queuedFrames)
        next.half(3)
        assertEquals(1, queue.queuedFrames)
        queue.takeWrite().run()
        assertArrayEquals(ByteArray(960) { 2 } + ByteArray(960) { 3 }, tap.writes.single())
    }

    @Test
    fun sameRateTapSwapCannotMixOrRedirectOldFrames() {
        repeat(5) { sink.half(1) }
        assertEquals(2, queue.queuedFrames)
        val old = tap
        val inFlight = queue.takeWrite()
        tap = Tap()
        inFlight.run()
        sink.half(2)
        assertTrue(old.writes.isEmpty())
        assertTrue(tap.writes.isEmpty())
        assertEquals(0, queue.queuedFrames)
        sink.half(2)
        assertEquals(1, queue.queuedFrames)
        queue.takeWrite().run()
        assertArrayEquals(ByteArray(1920) { 2 }, tap.writes.single())
    }

    @Test
    fun stereoIsDownmixedToExactTwentyMsAtEachTxRate() {
        for (rate in listOf(48_000, 32_000, 16_000, 8_000)) {
            tap = Tap(rate)
            val input = ByteBuffer.allocateDirect(480 * 4).order(ByteOrder.LITTLE_ENDIAN)
            repeat(480) { input.putShort(-8_000).putShort(2_000) }
            input.flip()
            repeat(2) { sink.onData(input, 16, 48_000, 2, 480, 0L) }
            assertEquals(0, input.position())
            assertEquals(1, queue.queuedFrames)
            queue.takeWrite().run()
            val pcm = ByteBuffer.wrap(tap.writes.single()).order(ByteOrder.LITTLE_ENDIAN)
            assertEquals(WavPcmToolkit.frameBytesForRate(rate), pcm.remaining())
            while (pcm.hasRemaining()) assertEquals(-3_000, pcm.short.toInt())
        }
    }

    @Test
    fun malformedOrStoppedInputDiscardsHalfFrame() {
        sink.half(1)
        sink.onData(ByteBuffer.allocate(959), 16, 48_000, 1, 480, 0L)
        sink.half(2)
        assertEquals(0, queue.queuedFrames)
        tap.stop()
        sink.half(3)
        tap.isRunning = true
        sink.half(4)
        assertEquals(0, queue.queuedFrames)
        sink.half(4)
        assertEquals(1, queue.queuedFrames)
        queue.takeWrite().run()
        assertArrayEquals(ByteArray(1920) { 4 }, tap.writes.single())
    }

    @Test
    fun stalledWriterDropsOldestCompleteFrame() {
        for (value in 1..11) repeat(2) { sink.half(value) }
        assertEquals(2, queue.queuedFrames)
        repeat(2) { queue.takeWrite().run() }
        assertEquals(listOf(10, 11), tap.writes.map { it.first().toInt() })
        assertEquals(9, queue.snapshot().dropped)
    }

    @Test
    fun staleHalfAndDequeuedFramesNeverReachModem() {
        repeat(3) { sink.half(1) }
        val held = queue.takeWrite()
        ns += RealtimePcmQueue.MAX_AGE_NS + 1
        held.run()
        sink.half(2)
        assertEquals(0, queue.queuedFrames)
        sink.half(3)
        ns += 7_000_000L
        queue.takeWrite().run()
        assertArrayEquals(ByteArray(960) { 2 } + ByteArray(960) { 3 }, tap.writes.single())
        assertEquals(RealtimePcmQueue.Sample(7, 1, 0, writeMaxMs = 0, skipped = 0), queue.snapshot())
    }

    @Test
    fun noDialingAudioOrHeldFramesCanReachTheModem() {
        var connected = false
        val q = UplinkPcmQueue(nowNs = { ns }, canSend = { connected }) { tap }
        val s = q.attach()
        repeat(201) { s.half(8) }
        assertEquals(0, q.queuedFrames)
        assertEquals(100, q.snapshot().skipped)
        connected = true
        repeat(2) { s.half(3) }
        val old = q.takeWrite()
        connected = false
        s.half(4)
        connected = true
        old.run()
        repeat(2) { s.half(7) }
        q.takeWrite().run()
        assertArrayEquals(ByteArray(1920) { 7 }, tap.writes.single())
        assertEquals(0, q.snapshot().dropped)
        q.detach(endSession = true)
        assertEquals(0, q.snapshot().skipped)
    }

    @Test
    fun passiveDiagnosticsSeparateMissingTapCallbacksFromFeedAndWriteGaps() {
        val windows = TxWindows(ns)
        queue.diagnostics = windows
        windows.sample(ns, null, CallEvent.ACTIVE)
        tap.isRunning = false
        repeat(6) {
            sink.half(9)
            ns += 10_000_000
        }
        tap.isRunning = true
        repeat(2) {
            sink.half(1)
            ns += 10_000_000
        }
        queue.takeWrite().run()
        ns += 40_000_000
        sink.half(2)
        ns += 10_000_000
        sink.half(2)
        ns += 20_000_000
        queue.takeWrite().run()
        val sample = windows.sample(ns, null, CallEvent.END)
        assertEquals(60L, sample.unavailableMs)
        assertEquals(TxTiming.Interval(10, 50), sample.sink)
        assertEquals(TxTiming.Interval(2, 60), sample.frames)
        assertEquals(TxTiming.Interval(2, 70), sample.writes)
        assertEquals(listOf(1, 2), tap.writes.map { it.first().toInt() })
        assertEquals(0, queue.snapshot().dropped)
    }
}
