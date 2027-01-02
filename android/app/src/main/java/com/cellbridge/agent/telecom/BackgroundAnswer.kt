package com.cellbridge.agent.telecom

import android.telecom.Call
import android.telecom.VideoProfile
import java.lang.reflect.Method

/**
 * ColorOS 16.23.1 wakes the handset both in answer() and on the direct
 * RINGING -> ACTIVE edge. Its default dialer can instead answer the same
 * cellular call via AUDIO_PROCESSING, then promote it without ringing again.
 * Entering processing answers the network call. Never use it for prewarming.
 */
internal class BackgroundAnswer {
    enum class Check { STATE_CHANGED, PICKUP_CHECK, PICKUP_DEADLINE, EXIT_CHECK, EXIT_DEADLINE }

    // Owned by the call event FIFO. One initial promotion plus one bounded
    // check for a dropped callback or a silently ignored Binder request.
    private var exits = 0

    fun advance(
        check: Check, liveState: () -> Int?, protect: () -> Boolean,
        afterFirstExit: () -> Unit = {}, exit: () -> Unit
    ): Boolean {
        when (liveState()) {
            Call.STATE_RINGING -> return check != Check.PICKUP_DEADLINE && check != Check.EXIT_DEADLINE
            Call.STATE_AUDIO_PROCESSING -> Unit
            Call.STATE_SIMULATED_RINGING -> return false
            else -> return true // Already active, held, cancelled, replaced or gone.
        }
        // If the modem just answered at the pickup deadline, allow a full
        // promotion window from that point instead of dropping a live call.
        if (check == Check.EXIT_DEADLINE) return false
        if (exits >= 2 || (exits > 0 && check != Check.EXIT_CHECK)) return true
        val muted = runCatching(protect).getOrDefault(false)
        if (liveState() != Call.STATE_AUDIO_PROCESSING) return true
        if (!muted) return false
        if (runCatching(exit).isFailure) return liveState() != Call.STATE_AUDIO_PROCESSING
        if (++exits == 1) afterFirstExit()
        return true
    }

    companion object {
        fun eligible(supported: Boolean, onlyCall: Boolean, videoState: Int, state: Int): Boolean =
            supported && onlyCall && videoState == VideoProfile.STATE_AUDIO_ONLY && state == Call.STATE_RINGING
    }
}

/** Both system methods must resolve before committing to this answer path. */
internal object TelecomBackgroundAudio {
    private data class Methods(val enter: Method, val exit: Method)

    private val methods by lazy {
        runCatching {
            Methods(
                Call::class.java.getMethod("enterBackgroundAudioProcessing"),
                Call::class.java.getMethod("exitBackgroundAudioProcessing", java.lang.Boolean.TYPE)
            )
        }.getOrNull()
    }

    @Volatile private var failed = false
    val available: Boolean get() = !failed && methods != null

    fun enter(call: Call) = invoke(requireNotNull(methods).enter, call)
    fun promote(call: Call) = invoke(requireNotNull(methods).exit, call, false)

    private fun invoke(method: Method, call: Call, vararg args: Any) {
        try {
            method.invoke(call, *args)
        } catch (e: Exception) {
            // A remote cancellation can change state during Binder dispatch.
            // Only a real access restriction should affect subsequent calls.
            if (e is IllegalAccessException || e is SecurityException || e.cause is SecurityException) failed = true
            throw e
        }
    }
}
