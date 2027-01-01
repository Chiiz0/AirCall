package com.cellbridge.agent.audio

/** Only a complete 20 ms read proves progress. Its samples may all be zero. */
internal class TelephonyRxRecovery {
    @Volatile private var lastFrameMs = 0L
    @Volatile var consecutiveErrors = 0
        private set
    private var delayMs = 50L

    fun opened(nowMs: Long) {
        lastFrameMs = nowMs
        consecutiveErrors = 0
    }

    fun frameReceived(nowMs: Long) {
        opened(nowMs)
        delayMs = 50L
    }

    fun stalled(nowMs: Long): Boolean = nowMs - lastFrameMs >= 2_500L

    fun shouldReopen(deadObject: Boolean, nowMs: Long): Boolean {
        consecutiveErrors++
        return deadObject || consecutiveErrors >= 50 || stalled(nowMs)
    }

    // An apparently successful open followed by another dead read must still back off.
    fun nextRetryDelayMs(): Long {
        val delay = delayMs
        delayMs = (delayMs * 2).coerceAtMost(2_000L)
        return delay
    }
}
