package com.cellbridge.agent.audio

/**
 * Feed raw 20 ms cellular frames only. A successful read, a valid device ID and
 * generated early media say nothing about whether the modem is delivering speech.
 */
internal class DownlinkHealth {
    enum class Recovery { NONE, REOPEN_RX, TRY_VOICE_CALL, FALLBACK }

    private var quietFrames = 0
    private var receivedSignal = false
    private var reopened = false
    private var triedMixed = false

    @Synchronized
    fun reset() {
        quietFrames = 0
        receivedSignal = false
        reopened = false
        triedMixed = false
    }

    @Synchronized
    fun observe(rms: Double) {
        // Ignore isolated quantization noise below one PCM16 step.
        if (rms < 1.0 / 32768) {
            quietFrames++
        } else {
            receivedSignal = true
            quietFrames = 0
        }
    }

    @Synchronized
    fun recovery(alreadyMixed: Boolean, routed: Boolean): Recovery {
        // After genuine audio, a pause on a valid route is normal. Keep monitoring
        // read stalls and lost routes independently.
        if (receivedSignal) {
            return if (!routed && quietFrames >= 150) Recovery.FALLBACK else Recovery.NONE
        }
        if (quietFrames < 75) return Recovery.NONE
        if (!reopened) {
            reopened = true
            quietFrames = 0
            return Recovery.REOPEN_RX
        }
        if (!alreadyMixed && !triedMixed) {
            triedMixed = true
            quietFrames = 0
            return Recovery.TRY_VOICE_CALL
        }
        return if (quietFrames >= 200) Recovery.FALLBACK else Recovery.NONE
    }
}
