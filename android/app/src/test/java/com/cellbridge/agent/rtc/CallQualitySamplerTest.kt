package com.cellbridge.agent.rtc

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.webrtc.RTCStats
import org.webrtc.RTCStatsReport
import java.math.BigInteger

class CallQualitySamplerTest {
    private val sampler = CallQualitySampler("one")
    private val empty = RealtimePcmQueue.Sample(null, null, null)
    private fun stat(id: String, type: String, vararg fields: Pair<String, Any>) =
        RTCStats(1_000L, type, id, mapOf(*fields))
    private fun report(vararg items: RTCStats) = RTCStatsReport(1_000L, items.associateBy { it.id })

    @Test fun firstMediaKeepsRawDeltasWithoutReportingPreRollAsSpeechLoss() {
        fun observe(n: Int, total: Int, hidden: Int) = requireNotNull(
            sampler.sample(report(stat("a", "inbound-rtp", "packetsReceived" to n,
                "totalSamplesReceived" to total, "concealedSamples" to hidden)), empty, empty)
        )
        observe(0, 0, 0)
        assertFalse(observe(0, 48000, 48000).hasConcealmentPct())
        val startup = observe(10, 96000, 95000)
        assertFalse(startup.hasConcealmentPct())
        val json = CallRecord.encode(1, "one", CallEvent.QUALITY, "active", null, startup, null, sampler.netEq)
        assertTrue(json.contains("\"first_media_window\":true"))
        assertTrue(json.contains("\"total_samples_delta\":48000"))
        assertTrue(json.contains("\"concealed_samples_delta\":47000"))
        val active = observe(96, 192480, 107974)
        assertEquals(13.44735, active.concealmentPct, 0.0001)
        assertFalse(requireNotNull(sampler.netEq).firstMedia)
        // A genuine stall after media has started must remain visible.
        assertEquals(100.0, observe(96, 240480, 155974).concealmentPct, 0.0)
        assertFalse(observe(1, 100, 0).hasConcealmentPct())
        assertNull(sampler.netEq)
    }

    @Test fun selectOnlyTestedNetEqProfilesAndKeepSamplingAfterLongRings() {
        for (ms in listOf(500, 2000)) {
            assertEquals("WebRTC-Audio-NetEqDecisionLogicConfig/packet_history_size_ms:$ms/",
                ReceiveAudioPolicy.trials(ms))
        }
        assertTrue(runCatching { ReceiveAudioPolicy.trials(0) }.isFailure)
        val start = CallRecord.encode(1, "one", CallEvent.START, null, null, null, null)
        assertTrue(start.contains("\"neteq_history_ms\":${ReceiveAudioPolicy.historyMs}"))
        assertEquals(1000L, ReceiveAudioPolicy.sampleIntervalMs(3, 0, false))
        assertEquals(2000L, ReceiveAudioPolicy.sampleIntervalMs(25, 0, false))
        assertEquals(1000L, ReceiveAudioPolicy.sampleIntervalMs(44, 19, true))
        assertEquals(2000L, ReceiveAudioPolicy.sampleIntervalMs(45, 20, true))
    }

    @Test
    fun temporaryIceOnlyReportKeepsEpochWithoutReusingStaleIntervalCounters() {
        val inbound = stat("a", "inbound-rtp", "packetsReceived" to 8,
            "jitterBufferDelay" to 1.0, "jitterBufferEmittedCount" to 100)
        val before = requireNotNull(sampler.sample(report(inbound), empty, empty))
        val ice = stat("p", "candidate-pair", "state" to "succeeded", "nominated" to true,
            "currentRoundTripTime" to 0.02)
        val during = requireNotNull(sampler.sample(report(ice), empty, empty))
        assertEquals(20, during.rttMs)
        assertFalse(during.hasPacketsReceived())
        assertEquals(before.streamEpoch, during.streamEpoch)
        val resumed = stat("a", "inbound-rtp", "packetsReceived" to 52,
            "jitterBufferDelay" to 3.0, "jitterBufferEmittedCount" to 200)
        val after = requireNotNull(sampler.sample(report(resumed), empty, empty))
        assertEquals(before.streamEpoch, after.streamEpoch)
        assertFalse(after.hasBufferMs())
    }

    @Test
    fun changingOnlyOneDirectionPreservesTheOtherDirectionsStatistics() {
        fun sample(rxSsrc: Int, sent: Int, samples: Int) = requireNotNull(sampler.sample(
            report(
                stat("in", "inbound-rtp", "ssrc" to rxSsrc, "packetsReceived" to samples / 100,
                    "jitterBufferDelay" to samples * 0.025, "jitterBufferEmittedCount" to samples),
                stat("out", "outbound-rtp", "ssrc" to 88, "packetsSent" to sent)
            ), empty, empty
        ))
        val base = sample(22, 100, 1000)
        val txReset = sample(22, 2, 2000)
        assertEquals(base.streamEpoch, txReset.streamEpoch)
        assertEquals(base.outboundEpoch + 1, txReset.outboundEpoch)
        assertEquals(25, txReset.bufferMs)
        val rxReset = sample(44, 50, 3000)
        assertEquals(base.streamEpoch + 1, rxReset.streamEpoch)
        assertEquals(txReset.outboundEpoch, rxReset.outboundEpoch)
        assertFalse(rxReset.hasBufferMs())
    }

    @Test
    fun selectedPairAndAudioCountersAreDirectionalAndUseMilliseconds() {
        val stats = report(
            stat("video", "inbound-rtp", "kind" to "video", "packetsReceived" to 999),
            stat("in", "inbound-rtp", "kind" to "audio", "packetsReceived" to BigInteger.valueOf(97),
                "packetsLost" to 3, "jitter" to 0.0098, "transportId" to "t"),
            stat("out", "outbound-rtp", "packetsSent" to 102L, "remoteId" to "remote"),
            stat("unrelated", "remote-inbound-rtp", "packetsLost" to 8),
            stat("remote", "remote-inbound-rtp", "packetsLost" to 2, "roundTripTime" to 0.074),
            stat("t", "transport", "selectedCandidatePairId" to "winning"),
            stat("loser", "candidate-pair", "nominated" to true, "state" to "succeeded", "currentRoundTripTime" to 0.333),
            stat("winning", "candidate-pair", "localCandidateId" to "L", "remoteCandidateId" to "R",
                "currentRoundTripTime" to 0.052),
            stat("L", "local-candidate", "candidateType" to "host", "protocol" to "UDP", "address" to "private"),
            stat("R", "remote-candidate", "candidateType" to "srflx", "protocol" to "udp", "ip" to "private")
        )
        val quality = requireNotNull(sampler.sample(stats,
            RealtimePcmQueue.Sample(12, 3, null), RealtimePcmQueue.Sample(7, 2, 1)))
        assertEquals("one", quality.callId)
        assertEquals("android", quality.source)
        assertEquals("host/udp->srflx/udp", quality.transport)
        assertEquals(52, quality.rttMs)
        assertEquals(74, quality.remoteRttMs)
        assertEquals(10, quality.jitterMs)
        assertEquals(97, quality.packetsReceived)
        assertEquals(3, quality.packetsLost)
        assertEquals(102, quality.packetsSent)
        assertEquals(2, quality.remoteLost)
        assertEquals(12, quality.queueMs)
        assertEquals(7, quality.txQueueMs)
        assertEquals(3, quality.dropped)
        assertEquals(2, quality.txDropped)
        assertEquals(1, quality.writeErrors)
        assertFalse(quality.hasRxErrors())
    }

    @Test
    fun missingOrInvalidFieldsNeverBecomeZeroOrRevealCandidateData() {
        assertNull(sampler.sample(report(), empty, empty))
        val stats = report(
            stat("in", "inbound-rtp", "packetsReceived" to 0L, "jitter" to Double.NaN, "packetsLost" to -1),
            stat("p", "candidate-pair", "selected" to true, "currentRoundTripTime" to Double.POSITIVE_INFINITY,
                "localCandidateId" to "L", "remoteCandidateId" to "R"),
            stat("L", "local-candidate", "candidateType" to "host", "protocol" to "udp"),
            stat("R", "remote-candidate", "candidateType" to "example-host", "protocol" to "tcp")
        )
        val quality = requireNotNull(sampler.sample(stats, empty, empty))
        assertEquals(true, quality.hasPacketsReceived())
        assertEquals(0, quality.packetsReceived)
        assertFalse(quality.hasTransport())
        assertFalse(quality.hasRttMs())
        assertFalse(quality.hasJitterMs())
        assertFalse(quality.hasPacketsLost())
        assertFalse(quality.hasRemoteLost())
        assertFalse(quality.hasWriteErrors())
        assertFalse(quality.hasQueueMs())
        assertFalse(quality.hasDropped())
    }

    @Test
    fun jitterBufferAndConcealmentUseIntervalDeltasAndResetOnStreamChanges() {
        fun sample(ssrc: Int, received: Int, delay: Double, emitted: Long, hidden: Long) =
            requireNotNull(sampler.sample(report(stat("in", "inbound-rtp",
                "ssrc" to ssrc, "packetsReceived" to received, "jitterBufferDelay" to delay,
                "jitterBufferEmittedCount" to emitted, "totalSamplesReceived" to emitted,
                "concealedSamples" to hidden)), empty, empty))

        val first = sample(11, 50, 10.0, 1000, 100)
        assertFalse(first.hasConcealmentPct())
        assertFalse(first.hasBufferMs())
        val second = sample(11, 100, 45.0, 2000, 105)
        assertEquals(35, second.bufferMs)
        assertEquals(0.5, second.concealmentPct, 0.001)
        assertEquals(first.streamEpoch, second.streamEpoch)
        val paused = sample(11, 100, 45.0, 2000, 105)
        assertFalse(paused.hasBufferMs())
        assertFalse(paused.hasConcealmentPct())
        val switched = sample(22, 101, 55.0, 3000, 110)
        assertEquals(first.streamEpoch + 1, switched.streamEpoch)
        assertFalse(switched.hasConcealmentPct())
        assertFalse(switched.hasBufferMs())
        val restarted = sample(22, 0, 0.0, 0, 0)
        assertEquals(switched.streamEpoch + 1, restarted.streamEpoch)
        assertFalse(restarted.hasBufferMs())
    }

    @Test
    fun netEqWindowIsLocalOnlyAndUsesEmittedSamplesForBothDelays() {
        fun observe(n: Int, target: Double, minimum: Double, inserted: Long, removed: Long, discarded: Long) =
            requireNotNull(sampler.sample(report(stat("in", "inbound-rtp",
                "packetsReceived" to 20, "jitterBufferEmittedCount" to n,
                "jitterBufferTargetDelay" to target, "jitterBufferMinimumDelay" to minimum,
                "insertedSamplesForDeceleration" to BigInteger.valueOf(inserted),
                "removedSamplesForAcceleration" to removed, "packetsDiscarded" to discarded
            )), empty, empty))
        val first = observe(10_000, 101.0, 77.0, 3_000_000_000L, 10, 7)
        assertNull(sampler.netEq)
        val second = observe(11_000, 144.6, 79.0, 3_000_000_480L, 10, 9)
        assertEquals(first, second) // No additional fields on the wire.
        assertEquals(NetEqWindow(44, 2, 480, 0, 2), sampler.netEq)
        val row = CallRecord.encode(1, "one", CallEvent.QUALITY, "active", null, second, null, sampler.netEq)
        assertTrue(row.contains("\"buffer_target_ms\":44"))
        assertTrue(row.contains("\"buffer_minimum_ms\":2"))
        assertTrue(row.contains("\"inserted_samples_for_deceleration_delta\":480"))
        assertTrue(row.contains("\"removed_samples_for_acceleration_delta\":0"))
        assertTrue(row.contains("\"packets_discarded_delta\":2"))
        val mismatch = CallRecord.encode(1, "other", CallEvent.QUALITY, null, null, second, null, sampler.netEq)
        assertFalse(mismatch.contains("buffer_target_ms"))
        observe(11_000, 144.6, 79.0, 3_000_000_480L, 10, 9)
        assertEquals(NetEqWindow(null, null, 0, 0, 0), sampler.netEq)
        observe(12_000, 144.6, 79.0, 3_000_000_480L, 13, 9)
        assertEquals(NetEqWindow(0, 0, 0, 3, 0), sampler.netEq)
        observe(13_000, 0.0, 0.0, 0, 0, 0)
        assertEquals(NetEqWindow(null, null, null, null, null), sampler.netEq)
        observe(1, 0.1, 0.1, 10, 10, 10)
        assertNull(sampler.netEq)
    }

    @Test
    fun netEqOmitsInvalidOrMissingCountersAndNeverBridgesStreamEpochs() {
        fun observe(ssrc: Int, n: Int, vararg extra: Pair<String, Any>) {
            sampler.sample(report(stat("in", "inbound-rtp", "ssrc" to ssrc,
                "packetsReceived" to n, "jitterBufferEmittedCount" to n,
                "jitterBufferTargetDelay" to n * 0.05, *extra)), empty, empty)
        }
        observe(7, 1, "packetsDiscarded" to 0)
        observe(7, 2, "jitterBufferMinimumDelay" to Double.NaN, "packetsDiscarded" to -1,
            "insertedSamplesForDeceleration" to 1.25, "removedSamplesForAcceleration" to -3)
        assertEquals(NetEqWindow(50, null, null, null, null), sampler.netEq)
        observe(7, 3, "packetsDiscarded" to 5, "insertedSamplesForDeceleration" to 4)
        assertEquals(NetEqWindow(50, null, null, null, null), sampler.netEq)
        observe(8, 4, "packetsDiscarded" to 9)
        assertNull(sampler.netEq)
        sampler.sample(report(), empty, empty)
        observe(8, 6, "packetsDiscarded" to 15)
        assertEquals(NetEqWindow(null, null, null, null, null), sampler.netEq)
    }
}
