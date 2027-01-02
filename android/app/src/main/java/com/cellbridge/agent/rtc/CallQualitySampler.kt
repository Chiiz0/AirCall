package com.cellbridge.agent.rtc

import com.cellbridge.agent.proto.v1.CallQuality
import org.webrtc.RTCStats
import org.webrtc.RTCStatsReport
import kotlin.math.roundToInt

/** Per-window inbound statistics for the local journal only. */
internal data class NetEqWindow(
    val targetMs: Int?, val minimumMs: Int?,
    val inserted: Long?, val removed: Long?, val discarded: Long?,
    val concealed: Long? = null, val total: Long? = null, val firstMedia: Boolean = false
)

/** One instance per PeerConnection. Never serialize RTCStats, candidate IDs, addresses or SDP. */
internal class CallQualitySampler(private val callId: String) {
    private data class Window(
        val delay: Double?, val emitted: Double?,
        val concealed: Long?, val total: Long?, val received: Int?,
        val target: Double?, val minimum: Double?,
        val inserted: Long?, val removed: Long?, val discarded: Long?
    )

    var netEq: NetEqWindow? = null
        private set

    private class StreamEpoch {
        private var id: String? = null
        private var ssrc: Long? = null
        private var packets: Int? = null
        var value = 1
            private set

        /** Missing RTP fields during renegotiation do not imply a stream change. */
        fun update(stream: RTCStats?, count: Int?): Boolean {
            if (stream == null) return false
            val nextSsrc = (stream.members["ssrc"] as? Number)?.toLong()
            val changed = (id != null && stream.id != id) ||
                (ssrc != null && nextSsrc != null && nextSsrc != ssrc) ||
                (count != null && count < (packets ?: 0))
            if (changed) value++
            id = stream.id
            if (changed || nextSsrc != null) ssrc = nextSsrc
            if (changed || count != null) packets = count
            return changed
        }
    }

    private var previous: Window? = null
    private val inboundEpoch = StreamEpoch()
    private val outboundEpoch = StreamEpoch()

    fun sample(
        report: RTCStatsReport,
        rxQueue: RealtimePcmQueue.Sample,
        txQueue: RealtimePcmQueue.Sample
    ): CallQuality? {
        val stats = report.statsMap
        val incoming = stats.values.firstOrNull { it.isAudio("inbound-rtp") }
        val outgoing = stats.values.firstOrNull { it.isAudio("outbound-rtp") }
        val remote = outgoing?.text("remoteId")?.let(stats::get)?.takeIf { it.isAudio("remote-inbound-rtp") }
            ?: stats.values.singleOrNull { it.isAudio("remote-inbound-rtp") &&
                (it.text("localId") == null || it.text("localId") == outgoing?.id) }
        val pair = selectedPair(stats, incoming?.text("transportId") ?: outgoing?.text("transportId"))
        val result = CallQuality.newBuilder().setCallId(callId).setSource("android")
        pair?.number("currentRoundTripTime")?.milliseconds()?.let(result::setRttMs)
        val local = pair?.text("localCandidateId")?.let(stats::get)?.candidateLabel()
        val peer = pair?.text("remoteCandidateId")?.let(stats::get)?.candidateLabel()
        if (local != null && peer != null) result.setTransport("$local->$peer")

        val received = incoming?.count("packetsReceived")
        val sent = outgoing?.count("packetsSent")
        val now = Window(
            incoming?.number("jitterBufferDelay"), incoming?.number("jitterBufferEmittedCount"),
            incoming?.counter("concealedSamples"), incoming?.counter("totalSamplesReceived"), received,
            incoming?.number("jitterBufferTargetDelay"), incoming?.number("jitterBufferMinimumDelay"),
            incoming?.counter("insertedSamplesForDeceleration"), incoming?.counter("removedSamplesForAcceleration"),
            incoming?.counter("packetsDiscarded")
        )
        val prev = if (inboundEpoch.update(incoming, received)) null else previous
        outboundEpoch.update(outgoing, sent)
        result.setStreamEpoch(inboundEpoch.value).setOutboundEpoch(outboundEpoch.value)
        incoming?.number("jitter")?.milliseconds()?.let(result::setJitterMs)
        received?.let(result::setPacketsReceived)
        incoming?.count("packetsLost")?.let(result::setPacketsLost)
        sent?.let(result::setPacketsSent)
        remote?.count("packetsLost")?.let(result::setRemoteLost)
        remote?.number("roundTripTime")?.milliseconds()?.let(result::setRemoteRttMs)
        val concealed = deltaCount(now.concealed, prev?.concealed)
        val total = deltaCount(now.total, prev?.total)
        if (prev != null) {
            deltaRatio(now.delay, prev.delay, now.emitted, prev.emitted)?.milliseconds()?.let(result::setBufferMs)
            // Before the first RTP packet, silent playout can already contribute
            // concealed samples. Do not present a pre-roll interval as speech loss.
            if (prev.received != 0 && total != null && total > 0 && concealed != null && concealed <= total) {
                result.setConcealmentPct(100.0 * concealed / total)
            }
        }
        // Both delay sums use the same emitted samples as jitterBufferDelay.
        // Counts are independent deltas and remain meaningful when no samples were emitted.
        netEq = if (prev == null ||
            (now.emitted != null && prev.emitted != null && now.emitted < prev.emitted)
        ) null else NetEqWindow(
            deltaRatio(now.target, prev.target, now.emitted, prev.emitted)?.milliseconds(),
            deltaRatio(now.minimum, prev.minimum, now.emitted, prev.emitted)?.milliseconds(),
            deltaCount(now.inserted, prev.inserted), deltaCount(now.removed, prev.removed),
            deltaCount(now.discarded, prev.discarded), concealed, total,
            firstMedia = prev.received == 0 && (received ?: 0) > 0
        )
        previous = now

        rxQueue.peakMs?.let(result::setQueueMs)
        rxQueue.dropped?.let(result::setDropped)
        txQueue.peakMs?.let(result::setTxQueueMs)
        txQueue.dropped?.let(result::setTxDropped)
        txQueue.writeErrors?.let(result::setWriteErrors)
        txQueue.writeMaxMs?.let(result::setTxWriteMaxMs)
        txQueue.skipped?.let(result::setTxSkipped)
        rxQueue.gapMs?.let(result::setRxGapMs)
        rxQueue.fillFrames?.let(result::setRxFillFrames)
        if (!result.hasPacketsReceived() && !result.hasPacketsSent() && !result.hasRttMs() &&
            !result.hasRemoteRttMs() && !result.hasJitterMs() && !result.hasTransport() &&
            !result.hasPacketsLost() && !result.hasRemoteLost() &&
            rxQueue.dropped == null && txQueue.dropped == null) return null
        return result.build()
    }

    private fun selectedPair(stats: Map<String, RTCStats>, transportId: String?): RTCStats? {
        val transport = transportId?.let(stats::get) ?: stats.values.singleOrNull { it.type == "transport" }
        val selected = transport?.text("selectedCandidatePairId")
        if (selected != null) return stats[selected]?.takeIf { it.type == "candidate-pair" }
        val pairs = stats.values.filter { it.type == "candidate-pair" }
        return pairs.singleOrNull { it.members["selected"] == true }
            ?: pairs.singleOrNull { it.members["nominated"] == true && it.text("state") == "succeeded" }
    }

    private fun RTCStats.candidateLabel(): String? {
        val kind = text("candidateType")?.lowercase() ?: return null
        val protocol = text("protocol")?.lowercase() ?: return null
        if (kind !in listOf("host", "srflx", "prflx", "relay") || protocol !in listOf("udp", "tcp")) return null
        return "$kind/$protocol"
    }

    private fun RTCStats.isAudio(expected: String) =
        type == expected && (text("kind") ?: text("mediaType") ?: "audio") == "audio"
    private fun RTCStats.text(key: String): String? = members[key] as? String
    private fun RTCStats.number(key: String): Double? =
        (members[key] as? Number)?.toDouble()?.takeIf { it.isFinite() && it >= 0 }
    private fun RTCStats.count(key: String) = number(key)?.takeIf { it <= Int.MAX_VALUE }?.toInt()
    private fun Double.milliseconds() = (this * 1000).takeIf { it <= Int.MAX_VALUE }?.roundToInt()

    private fun RTCStats.counter(key: String): Long? =
        number(key)?.takeIf { it < Long.MAX_VALUE.toDouble() && it % 1.0 == 0.0 }?.toLong()

    private fun deltaCount(value: Long?, old: Long?): Long? =
        if (value == null || old == null || value < old) null else value - old

    private fun deltaRatio(value: Double?, old: Double?, count: Double?, oldCount: Double?): Double? {
        if (value == null || old == null || count == null || oldCount == null ||
            count <= oldCount || value < old) return null
        return (value - old) / (count - oldCount)
    }
}
