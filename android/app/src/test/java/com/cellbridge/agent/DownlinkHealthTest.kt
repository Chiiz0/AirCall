package com.cellbridge.agent

import com.cellbridge.agent.audio.DownlinkHealth
import com.cellbridge.agent.audio.WavPcmToolkit
import com.cellbridge.agent.audio.DownlinkHealth.Recovery
import org.junit.Assert.assertEquals
import org.junit.Test

class DownlinkHealthTest {
    private val health = DownlinkHealth()

    private fun silence(frames: Int, routed: Boolean = true): Recovery {
        repeat(frames) { health.observe(0.0) }
        return health.recovery(routed)
    }

    @Test fun earlyHandoffRequiresAffectedHandsetAutoAndSustainedOutOfBandRinging() {
        assertEquals(false, DownlinkHealth.needsEarlyDirectRoute("PHB110", true, true, 24))
        assertEquals(true, DownlinkHealth.needsEarlyDirectRoute("PHB110", true, true, 25))
        assertEquals(false, DownlinkHealth.needsEarlyDirectRoute("PHB110", true, true, 250, hasEarlyMedia = true))
        assertEquals(false, DownlinkHealth.needsEarlyDirectRoute("PHB110", false, true, 150))
        assertEquals(false, DownlinkHealth.needsEarlyDirectRoute("PHB110", true, false, 150))
        assertEquals(false, DownlinkHealth.needsEarlyDirectRoute("Other", true, true, 150))
    }

    @Test fun fastAnswerBypassesFailedRxProbesOnAffectedDevice() {
        repeat(50) { health.observe(0.0) }
        assertEquals(Recovery.FALLBACK, health.recovery(routed = true, preferDirect = true))
        health.observe(0.015)
        repeat(500) { health.observe(0.0) }
        assertEquals(Recovery.NONE, health.recovery(routed = true, preferDirect = true))
    }

    @Test fun routedZerosStillTriggerBoundedRecovery() {
        assertEquals(Recovery.NONE, silence(74))
        assertEquals(Recovery.REOPEN_RX, silence(1))
        assertEquals(Recovery.NONE, silence(74))
        assertEquals(Recovery.DIRECT_RX, silence(1))
        assertEquals(Recovery.NONE, silence(199))
        assertEquals(Recovery.FALLBACK, silence(1))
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

    @Test fun directRxDoesNotInterruptTheWorkingUplinkForANormalPause() {
        assertEquals(Recovery.REOPEN_RX, silence(75))
        assertEquals(Recovery.DIRECT_RX, silence(75))
        health.observe(0.02)
        assertEquals(Recovery.NONE, silence(500))
    }

    @Test fun rxOnlyRecoveryPreservesTwentyMillisecondFrames() {
        for (rate in listOf(8000, 16000, 32000, 48000)) {
            val pcm = ByteArray(WavPcmToolkit.frameBytesForRate(rate)) { 1 }
            val out = WavPcmToolkit.resamplePcm16Mono(pcm, rate, 48000)
            assertEquals(1920, out.size)
            assertEquals(WavPcmToolkit.computeRms(pcm), WavPcmToolkit.computeRms(out), 0.0001)
        }
    }
}
