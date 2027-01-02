package com.cellbridge.agent.audio

/**
 * Published as one state so the PCM workers cannot see CONNECTED and RINGING
 * simultaneously. Only the active phase permits writing to the modem.
 */
internal enum class CellularPhase(val wire: String) {
    DIALING("dialing"), RINGING("ringing"), ACTIVE("active"), HELD("held"), ENDED("ended");

    val canSend: Boolean get() = this == ACTIVE
}

internal object CallRoutePolicy {
    fun protectIncomingRx(model: String, auto: Boolean, incoming: Boolean, phase: CellularPhase): Boolean =
        auto && incoming && phase == CellularPhase.ACTIVE && model.equals("PHB110", ignoreCase = true)

    // On PHB110, playing to TELEPHONY_TX before a cellular call exists causes
    // repeated AudioFlinger invalidations, even if no PCM has been written.
    // Leave inbound, explicit strategies and the stand-alone audio probe alone.
    fun deferRedirectTx(model: String, auto: Boolean, probe: Boolean, phase: CellularPhase): Boolean =
        model.equals("PHB110", ignoreCase = true) && auto && !probe &&
            (phase == CellularPhase.DIALING || phase == CellularPhase.RINGING)

    // A healthy digital RX does not imply an isolated earpiece on ColorOS.
    // On unrelated HALs muting in mode 5 can mute the independent modem RX.
    fun protectRedirect(model: String): Boolean = model.equals("PHB110", ignoreCase = true)

    // Unregistering the submix also changes output devices. On ColorOS keep it
    // for the life of this outgoing call instead of doing so during ACTIVE.
    fun retainSignallingRoute(model: String): Boolean = model.equals("PHB110", ignoreCase = true)

    // Route verification occurs after startRecording. PHB110 has a verified
    // dedicated downlink, so never request a mic-capable fallback on this ROM.
    fun allowPinnedRecognition(model: String): Boolean = !model.equals("PHB110", ignoreCase = true)
}

/** Fixed numeric codes keep local diagnostics free of device names and identifiers. */
internal data class RouteDecision(
    val action: Action, val quietFrames: Int, val routed: Boolean, val silenced: Boolean?,
    val atMs: Long = System.currentTimeMillis()
) {
    enum class Action(val code: Int) {
        WAIT_SPEECH(1), REOPEN_RX(2), DIRECT_RX(3), SILENT_FALLBACK(4), READ_ERRORS(5),
        READ_STALL(6), TX_FAILED(7), EARLY_DIRECT(8), RX_OPEN_FAILED(9)
    }
}

/** One instance per bridge. A late recovery can only account to its own call.
 * Records explicit repairs (including unsuccessful attempts), not HAL-internal
 * invalidations. Initial negotiation and normal deferred TX startup are excluded.
 */
internal class CallRouteHealth(private val nowNs: () -> Long = System::nanoTime) {
    // Keep a bounded set of IDs from accepted taps so the post-call audit
    // can distinguish our RX from another app starting a recording.
    private val sessions = LinkedHashSet<Int>()
    @Synchronized fun observeInput(id: Int) {
        if (id <= 0) return
        sessions.add(id)
        if (sessions.size > 32) sessions.remove(sessions.first())
    }

    @Synchronized fun hasInputs(): Boolean = sessions.isNotEmpty()
    @Synchronized fun ownsInput(id: Int): Boolean = id in sessions

    @Volatile var switches: Int = 0
        private set
    @Volatile var maxMs: Int = 0
        private set
    @Volatile var lastDecision: RouteDecision? = null

    fun <T> repair(block: () -> T): T {
        val start = nowNs()
        try {
            return block()
        } finally {
            val ms = ((nowNs() - start) / 1_000_000L).coerceIn(0L, Int.MAX_VALUE.toLong()).toInt()
            synchronized(this) {
                maxMs = maxOf(maxMs, ms)
                switches++
            }
        }
    }
}
