package com.cellbridge.agent

import com.cellbridge.agent.audio.DownlinkHealth
import com.cellbridge.agent.audio.CallRoutePolicy
import com.cellbridge.agent.audio.CellularPhase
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

    @Test fun incomingGraceAppliesOnlyToAutomaticConnectedPhb110Calls() {
        for (phase in CellularPhase.values()) {
            assertEquals(phase == CellularPhase.ACTIVE,
                CallRoutePolicy.protectIncomingRx("phb110", true, true, phase))
            assertEquals(false, CallRoutePolicy.protectIncomingRx("PHB110", false, true, phase))
            assertEquals(false, CallRoutePolicy.protectIncomingRx("PHB110", true, false, phase))
            assertEquals(false, CallRoutePolicy.protectIncomingRx("Other", true, true, phase))
        }
    }

    @Test fun incomingFirstWordAfterLegacyThresholdKeepsBothTracks() {
        var time = 0L
        val incoming = DownlinkHealth { time }
        // 58 x 20ms reproduces the observed 1.16s lifetime before teardown.
        repeat(58) { incoming.observe(0.0); time += 20_000_000L }
        assertEquals(Recovery.WAIT_FOR_SPEECH, incoming.incomingRecovery(true, false))
        incoming.observe(0.01)
        repeat(500) { incoming.observe(0.0); time += 20_000_000L }
        assertEquals(Recovery.NONE, incoming.incomingRecovery(true, false))
        assertEquals(Recovery.FALLBACK, incoming.incomingRecovery(false, false))
    }

    @Test fun incomingZerosTryRxAloneOnceThenRecoverWithoutWaitingIndefinitely() {
        var time = 0L
        val incoming = DownlinkHealth { time }
        repeat(100) { incoming.observe(0.0) }
        assertEquals(Recovery.WAIT_FOR_SPEECH, incoming.incomingRecovery(true, null))
        time += 2_000_000_000L
        assertEquals(Recovery.DIRECT_RX, incoming.incomingRecovery(true, null))
        assertEquals(true, incoming.claimIncoming(Recovery.DIRECT_RX, true, null))
        repeat(49) { incoming.observe(0.0); time += 20_000_000L }
        assertEquals(Recovery.NONE, incoming.incomingRecovery(true, false))
        incoming.observe(0.0)
        assertEquals(Recovery.FALLBACK, incoming.incomingRecovery(true, false))
        assertEquals(true, incoming.claimIncoming(Recovery.FALLBACK, true, false))
        incoming.reset()
        assertEquals(0, incoming.quietCount())
        repeat(100) { incoming.observe(0.0); time += 20_000_000L }
        assertEquals(Recovery.DIRECT_RX, incoming.incomingRecovery(true, false))
    }

    @Test fun firstWordOrResumeWhileWaitingForRouteLockCancelsRecovery() {
        var time = 0L
        val incoming = DownlinkHealth { time }
        repeat(100) { incoming.observe(0.0); time += 20_000_000L }
        val probe = incoming.incomingRecovery(true, false)
        incoming.observe(0.004)
        assertEquals(false, incoming.claimIncoming(probe, true, false))
        incoming.reset()
        repeat(50) { incoming.observe(0.0); time += 20_000_000L }
        val failed = incoming.incomingRecovery(true, true)
        assertEquals(Recovery.FALLBACK, failed)
        assertEquals(failed, incoming.incomingRecovery(false, false))
        assertEquals(false, incoming.claimIncoming(failed, true, false))
        incoming.reset()
        assertEquals(false, incoming.claimIncoming(failed, true, true))
    }

    @Test fun signalOnReplacementRxDoesNotTriggerFullHandoff() {
        var time = 0L
        val incoming = DownlinkHealth { time }
        repeat(100) { incoming.observe(0.0); time += 20_000_000L }
        assertEquals(true, incoming.claimIncoming(Recovery.DIRECT_RX, true, false))
        repeat(50) { incoming.observe(0.0); time += 20_000_000L }
        val action = incoming.incomingRecovery(true, false)
        assertEquals(Recovery.FALLBACK, action)
        incoming.observe(0.005)
        assertEquals(false, incoming.claimIncoming(action, true, false))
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
