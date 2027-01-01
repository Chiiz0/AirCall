package com.cellbridge.agent.rtc

import com.cellbridge.agent.audio.WavPcmToolkit
import org.webrtc.audio.WebRtcAudioRecord
import java.nio.ByteBuffer
import java.util.ArrayDeque

/** One 20 ms capture at a time, pulled as two 10 ms blocks by the ADM clock.
 * Keep one extra frame for scheduling jitter. Never replay missed clock ticks. */
internal class DigitalCapture : WebRtcAudioRecord.Source {
    private class Frame(val samples: ByteArray, val at: Long, var offset: Int = 0)

    private val frames = ArrayDeque<Frame>(2)
    private var session: Any? = null
    private var lastCapture: Long? = null
    private var peakGap = -1L
    private var peakWait = -1L
    private var dropped = 0
    private var filled = 0

    @Synchronized
    fun start(owner: Any?) {
        session = owner
        frames.clear()
        lastCapture = null
        peakWait = -1
        peakGap = -1
        dropped = 0
        filled = 0
    }

    @Synchronized
    fun flush() {
        frames.clear()
    }

    fun offer(owner: Any, pcm: ByteArray, at: Long = System.nanoTime()) {
        val rate = pcm.size * 25
        if (rate != 48000 && rate != 32000 && rate != 16000 && rate != 8000) return
        val samples = if (rate == 48000) pcm.copyOf() else WavPcmToolkit.resamplePcm16Mono(pcm, rate, 48000)
        synchronized(this) {
            if (session !== owner) return
            lastCapture?.let { peakGap = maxOf(peakGap, at - it) }
            lastCapture = at
            if (frames.size >= 2) {
                frames.removeFirst()
                dropped++
            }
            frames.addLast(Frame(samples, at))
        }
    }

    @Synchronized
    override fun read10ms(destination: ByteBuffer, nowNs: Long) {
        if (session == null) return
        while (frames.isNotEmpty()) {
            val head = frames.first
            val elapsed = nowNs - head.at
            if (elapsed > RealtimePcmQueue.MAX_AGE_NS) {
                frames.removeFirst()
                dropped++
                continue
            }
            if (head.offset == 0) peakWait = maxOf(peakWait, elapsed.coerceAtLeast(0))
            destination.put(head.samples, head.offset, 960)
            head.offset += 960
            if (head.offset == head.samples.size) frames.removeFirst()
            return
        }
        // Empty destination makes the ADM submit exactly 10 ms of zeros.
        filled++
    }

    @Synchronized
    fun snapshot(now: Long = System.nanoTime()): RealtimePcmQueue.Sample {
        if (session == null) return RealtimePcmQueue.Sample(null, null, null)
        lastCapture?.let { peakGap = maxOf(peakGap, now - it) }
        val sample = RealtimePcmQueue.Sample(
            peakWait.ms(), dropped, null, gapMs = peakGap.ms(), fillFrames = filled
        )
        peakWait = -1
        peakGap = -1
        return sample
    }

    private fun Long.ms() = takeIf { it >= 0 }?.let { ((it + 500_000L) / 1_000_000L).toInt() }
}
