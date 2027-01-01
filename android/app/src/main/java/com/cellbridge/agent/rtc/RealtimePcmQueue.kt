package com.cellbridge.agent.rtc

import com.cellbridge.agent.audio.WavPcmToolkit
import java.util.concurrent.ArrayBlockingQueue

/** At most two waiting 20 ms frames. Also reject a stale frame when the producer stalls. */
internal class RealtimePcmQueue(private val nowNs: () -> Long = System::nanoTime) {
    companion object {
        const val MAX_AGE_NS = 3L * WavPcmToolkit.FRAME_DURATION_MS * 1_000_000L
    }

    private val ready = ArrayBlockingQueue<Runnable>(2)
    @Volatile private var counters = Counters()

    val size: Int get() = ready.size
    fun take(): Runnable = ready.take()
    fun snapshot(): Sample = counters.snapshot()

    @Synchronized
    fun clear(endSession: Boolean = false) {
        ready.clear()
        if (endSession) counters = Counters()
    }

    /** Null means no write was attempted, false means short/failed write. */
    @Synchronized
    fun offer(firstSampleNs: Long, write: (Long) -> Boolean?) {
        val enqueuedNs = nowNs()
        val owner = counters
        val frame = Runnable {
            if (counters !== owner) return@Runnable
            val start = nowNs()
            if (start - firstSampleNs > MAX_AGE_NS) {
                owner.discard()
                return@Runnable
            }
            owner.waited(start - enqueuedNs)
            write(enqueuedNs)?.let { owner.wrote(it, nowNs() - start) }
        }
        if (!ready.offer(frame)) {
            if (ready.poll() != null) owner.discard()
            ready.offer(frame)
        }
    }

    data class Sample(
        val peakMs: Int?, val dropped: Int?, val writeErrors: Int?,
        val writeMaxMs: Int? = null, val skipped: Int? = null,
        val gapMs: Int? = null, val fillFrames: Int? = null
    )

    // Swapped at teardown so even a blocked write can only update its own call.
    private class Counters {
        private var peakNs = -1L
        private var discarded: Int? = null
        private var errors: Int? = null
        private var writeMaxNs = -1L

        @Synchronized fun discard() { discarded = (discarded ?: 0) + 1 }
        @Synchronized fun waited(ns: Long) {
            peakNs = maxOf(peakNs, ns)
            if (discarded == null) discarded = 0
        }
        @Synchronized fun wrote(ok: Boolean, durationNs: Long) {
            writeMaxNs = maxOf(writeMaxNs, durationNs)
            errors = (errors ?: 0) + if (ok) 0 else 1
        }
        @Synchronized fun snapshot(): Sample {
            val ms = peakNs.takeIf { it >= 0 }?.let { ((it + 500_000L) / 1_000_000L).toInt() }
            peakNs = -1L
            val writeMs = writeMaxNs.takeIf { it >= 0 }?.let { ((it + 500_000L) / 1_000_000L).toInt() }
            writeMaxNs = -1
            return Sample(ms, discarded, errors, writeMs)
        }
    }
}
