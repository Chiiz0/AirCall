package com.cellbridge.agent.rtc

import java.util.concurrent.atomic.AtomicLong

/** One producer for each counter (decoder or TX worker). No logging, JNI or locks here. */
internal class TxTiming {
    class Cadence {
        private var lastNs = Long.MIN_VALUE
        private val peakNs = AtomicLong()
        private val events = AtomicLong()

        fun mark(nowNs: Long) {
            val previous = lastNs
            lastNs = nowNs
            if (previous != Long.MIN_VALUE) {
                val gap = nowNs - previous
                if (gap > peakNs.get()) peakNs.set(gap)
            }
            events.incrementAndGet()
        }

        fun drain(): Interval {
            val peak = peakNs.getAndSet(0)
            return Interval(events.getAndSet(0), if (peak > 0) (peak + 500_000) / 1_000_000 else null)
        }
    }

    data class Interval(val count: Long, val maxGapMs: Long?)

    val sink = Cadence()   // Remote PCM callback, normally 10 ms.
    val frames = Cadence() // Complete 20 ms frame offered to the queue.
    val writes = Cadence() // Successful blocking write completion.
    val unavailableNs = AtomicLong()
}

/** The reference is for identity comparison only. It never goes to the journal. */
internal class TxReading(val identity: Any, val sampleRate: Int, val underruns: Int?)

internal data class TxWindow(
    val stage: Stage, val windowMs: Long, val activeMs: Long?,
    val trackEpoch: Int?, val sampleRate: Int?, val underruns: Int?, val delta: Int?,
    val sink: TxTiming.Interval?, val frames: TxTiming.Interval?, val writes: TxTiming.Interval?,
    val unavailableMs: Long?
) {
    enum class Stage { BEFORE_ACTIVE, STARTUP, ACTIVE, HELD }
}

/** One lifetime per PeerConnection. Called only on the bridge dispatcher and stats worker. */
internal class TxWindows(private var startNs: Long) {
    private var activeNs: Long? = null
    private var held = false
    private var identity: Any? = null
    private var lastCount: Int? = null
    private var epoch = 0
    @Volatile var timing: TxTiming? = null
        private set

    // Close the preceding window before changing phase. The final window retains
    // its original phase so even a very short call can be identified at call.end.
    fun sample(nowNs: Long, reading: TxReading?, event: CallEvent): TxWindow {
        val connectedAt = activeNs
        val activeMs = connectedAt?.let { (nowNs - it) / 1_000_000 }
        val stage = when {
            held -> TxWindow.Stage.HELD
            connectedAt == null -> TxWindow.Stage.BEFORE_ACTIVE
            startNs - connectedAt < 3_000_000_000L -> TxWindow.Stage.STARTUP
            else -> TxWindow.Stage.ACTIVE
        }
        val count = reading?.underruns?.takeIf { it >= 0 }
        val replaced = reading != null && reading.identity !== identity
        if (replaced) epoch++
        // A new post-connect track starts at zero. An already playing track at
        // answer gets its own baseline, never charged to the first active window.
        val previous = lastCount
        val delta = when {
            count == null -> null
            replaced && activeMs != null -> count
            replaced || previous == null || count < previous -> null
            else -> count - previous
        }
        if (reading != null) identity = reading.identity
        lastCount = count
        val pulses = timing
        val result = TxWindow(
            stage, (nowNs - startNs) / 1_000_000, activeMs,
            reading?.let { epoch }, reading?.sampleRate, count, delta,
            pulses?.sink?.drain(), pulses?.frames?.drain(), pulses?.writes?.drain(),
            pulses?.unavailableNs?.getAndSet(0)?.let { (it + 500_000) / 1_000_000 }
        )
        startNs = nowNs
        when (event) {
            CallEvent.ACTIVE -> if (activeNs == null) {
                activeNs = nowNs
                held = false
                timing = TxTiming()
            }
            CallEvent.HELD, CallEvent.END -> {
                held = true
                activeNs = null
                timing = null
                if (event == CallEvent.END) identity = null
            }
            else -> Unit
        }
        return result
    }
}
