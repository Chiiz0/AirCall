package com.cellbridge.agent.rtc

import com.cellbridge.agent.BuildConfig

/**
 * Keep the adaptive delay and packet capacity intact. A route change can
 * shift the sender clock once; retaining that old time reference for two
 * seconds biases several successive NetEq delay estimates.
 */
internal object ReceiveAudioPolicy {
    const val historyMs = BuildConfig.NETEQ_HISTORY_MS

    fun trials(ms: Int = historyMs): String {
        require(ms == 500 || ms == 2000)
        return "WebRTC-Audio-NetEqDecisionLogicConfig/packet_history_size_ms:$ms/"
    }

    // A long ring must not use up the high-resolution sampling of early speech.
    fun sampleIntervalMs(total: Int, active: Int, talking: Boolean): Long =
        if (total < 20 || (talking && active < 20)) 1_000L else 2_000L
}
