package com.cellbridge.agent.audio

/**
 * Feed raw 20 ms cellular frames only. A successful read, a valid device ID and
 * generated early media say nothing about whether the modem is delivering speech.
 */
internal class DownlinkHealth(private val nowNs: () -> Long = System::nanoTime) {
    companion object {
        // On PHB110 an out-of-band call can have working TX but permanently
        // silent RX in mode 5. Transfer to the system call mode during alerting,
        // well before answer. Preserve any real early media and manual choices.
        fun needsEarlyDirectRoute(
            model: String, auto: Boolean, alerting: Boolean, silentFrames: Int, hasEarlyMedia: Boolean = false
        ): Boolean = auto && model.equals("PHB110", ignoreCase = true) &&
            alerting && !hasEarlyMedia && silentFrames >= 25 // 500 ms without carrier audio
    }

    enum class Recovery { NONE, REOPEN_RX, DIRECT_RX, FALLBACK, WAIT_FOR_SPEECH }

    // Never recover by selecting VOICE_CALL. A live uplink would be counted
    // as healthy downlink audio and sent back to the caller.
    private var quietFrames = 0
    private var quietSinceNs = 0L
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
            if (quietFrames == 0) quietSinceNs = nowNs()
            quietFrames++
        } else {
            receivedSignal = true
            quietFrames = 0
        }
    }

    @Synchronized fun quietCount(): Int = quietFrames

    // A PHB110 incoming tap was just opened after ACTIVE. Unlike a pre-dial
    // tap it has not crossed a modem state change. A caller can take over a
    // second to speak. Require real elapsed time as well as frame count, so
    // a burst from AudioRecord cannot exhaust the startup window.
    @Synchronized
    fun incomingRecovery(routed: Boolean, silenced: Boolean?): Recovery {
        if (receivedSignal) return recovery(routed, preferDirect = true)
        if (quietFrames < 50) return Recovery.NONE
        if (!routed || silenced == true) return Recovery.FALLBACK
        val frames = if (triedDirect) 50 else 100
        val elapsed = nowNs() - quietSinceNs
        if (quietFrames < frames ||
            elapsed < (frames - 1) * WavPcmToolkit.FRAME_DURATION_MS * 1_000_000L
        ) return Recovery.WAIT_FOR_SPEECH
        return if (triedDirect) Recovery.FALLBACK else Recovery.DIRECT_RX
    }

    // Recheck once we own the route lock. A first word, hold/resume or a
    // repaired route can invalidate the earlier watchdog observation.
    @Synchronized
    fun claimIncoming(action: Recovery, routed: Boolean, silenced: Boolean?): Boolean {
        if (action != Recovery.DIRECT_RX && action != Recovery.FALLBACK) return false
        if (incomingRecovery(routed, silenced) != action) return false
        if (action == Recovery.DIRECT_RX) {
            triedDirect = true
            quietFrames = 0
        }
        return true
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
