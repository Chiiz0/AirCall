package com.cellbridge.agent.rtc

import java.nio.ByteBuffer
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Test

class DigitalCaptureTest {
    private val source = DigitalCapture()
    private val id = Any()
    private fun read(ms: Long): ByteArray {
        val out = ByteBuffer.allocateDirect(960)
        source.read10ms(out, ms * 1_000_000)
        out.flip()
        return ByteArray(out.remaining()).also { out.get(it) }
    }

    @Test
    fun splitFramesResampleAndResumeWithoutBacklog() {
        source.start(id)
        for (rate in listOf(8000, 16000, 32000, 48000)) {
            source.offer(id, ByteArray(rate / 25) { 4 }, 0)
            assertArrayEquals(ByteArray(960) { 4 }, read(1))
            assertArrayEquals(ByteArray(960) { 4 }, read(11))
        }
        repeat(120) { assertEquals(0, read(21L + 10 * it).size) }
        source.offer(id, ByteArray(1920) { 7 }, 1_220_000_000)
        assertArrayEquals(ByteArray(960) { 7 }, read(1221))
        val q = source.snapshot(1_222_000_000)
        assertEquals(120, q.fillFrames)
        assertEquals(1220, q.gapMs)
        assertEquals(0, q.dropped)
        assertEquals(2, source.snapshot(1_222_000_000).gapMs)
    }

    @Test
    fun lateFramesOldOwnersAndRingbackAreNeverReplayed() {
        source.start(id)
        for (i in 1..3) source.offer(id, ByteArray(1920) { i.toByte() }, 0)
        assertEquals(2, read(1)[0].toInt())
        assertEquals(0, read(70).size)
        assertEquals(3, source.snapshot(71_000_000).dropped)
        source.offer(id, ByteArray(1920), 100_000_000)
        source.flush()
        assertEquals(0, read(101).size)
        source.start(Any())
        source.offer(id, ByteArray(1920), 102_000_000)
        assertEquals(0, read(103).size)
        assertEquals(0, source.snapshot(104_000_000).dropped)
    }
}
