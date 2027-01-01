package com.cellbridge.agent

import com.cellbridge.agent.audio.DownlinkHealth
import com.cellbridge.agent.audio.DownlinkHealth.Recovery
import org.junit.Assert.assertEquals
import org.junit.Test

class DownlinkHealthTest {
    private val health = DownlinkHealth()

    private fun silence(frames: Int, mixed: Boolean = false, routed: Boolean = true): Recovery {
        repeat(frames) { health.observe(0.0) }
        return health.recovery(mixed, routed)
    }

    @Test fun routedZerosStillTriggerBoundedRecovery() {
        assertEquals(Recovery.NONE, silence(74))
        assertEquals(Recovery.REOPEN_RX, silence(1))
        assertEquals(Recovery.NONE, silence(74))
        assertEquals(Recovery.TRY_VOICE_CALL, silence(1))
        assertEquals(Recovery.NONE, silence(199, mixed = true))
        assertEquals(Recovery.FALLBACK, silence(1, mixed = true))
    }

    @Test fun freshIsolatedAudioDoesNotSwitchToMixedCapture() {
        assertEquals(Recovery.REOPEN_RX, silence(80))
        health.observe(0.015)
        assertEquals(Recovery.NONE, silence(1000))
        assertEquals(Recovery.FALLBACK, silence(1, routed = false))
    }

    @Test fun noiseBelowOnePcmStepAndPreviousCallDoNotMaskFailure() {
        health.observe(0.04)
        health.reset()
        repeat(100) { health.observe(0.000006) }
        assertEquals(Recovery.REOPEN_RX, silence(0))
    }

    @Test fun mixedSourceIsNotRetriedForever() {
        assertEquals(Recovery.REOPEN_RX, silence(75, mixed = true))
        assertEquals(Recovery.NONE, silence(75, mixed = true))
        assertEquals(Recovery.FALLBACK, silence(125, mixed = true))
    }
}
