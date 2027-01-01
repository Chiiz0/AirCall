package com.cellbridge.agent.audio

/**
 * Feed raw 20 ms cellular frames only. A successful read, a valid device ID and
 * generated early media say nothing about whether the modem is delivering speech.
 */
internal class DownlinkHealth {
    companion object {
        // On PHB110 an out-of-band call can have working TX but permanently
        // silent RX in mode 5. Transfer to the system call mode during alerting,
        // well before answer. Preserve any real early media and manual choices.
        fun needsEarlyDirectRoute(
            model: String, auto: Boolean, alerting: Boolean, silentFrames: Int, hasEarlyMedia: Boolean = false
        ): Boolean = auto && model.equals("PHB110", ignoreCase = true) &&
            alerting && !hasEarlyMedia && silentFrames >= 25 // 500 ms without carrier audio
    }

    enum class Recovery { NONE, REOPEN_RX, DIRECT_RX, FALLBACK }

    // Never recover by selecting VOICE_CALL. A live uplink would be counted
    // as healthy downlink audio and sent back to the caller.
    private var quietFrames = 0
    private var receivedSignal = false
    private var reopened = false
    private var triedDirect = false

    @Synchronized
    fun reset() {
        quietFrames = 0
        receivedSignal = false
        reopened = false
        triedDirect = false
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
    fun recovery(routed: Boolean, preferDirect: Boolean = false): Recovery {
        // After genuine audio, a pause on a valid route is normal. Keep monitoring
        // read stalls and lost routes independently.
        if (receivedSignal) {
            return if (!routed && quietFrames >= 150) Recovery.FALLBACK else Recovery.NONE
        }
        if (preferDirect) return if (quietFrames >= 50) Recovery.FALLBACK else Recovery.NONE
        if (quietFrames < 75) return Recovery.NONE
        if (!reopened) {
            reopened = true
            quietFrames = 0
            return Recovery.REOPEN_RX
        }
        if (!triedDirect) {
            triedDirect = true
            quietFrames = 0
            return Recovery.DIRECT_RX
        }
        return if (quietFrames >= 200) Recovery.FALLBACK else Recovery.NONE
    }
}
