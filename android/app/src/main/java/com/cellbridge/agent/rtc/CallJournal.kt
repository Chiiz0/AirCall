package com.cellbridge.agent.rtc

import android.content.Context
import com.cellbridge.agent.audio.RouteDecision
import com.cellbridge.agent.proto.v1.CallQuality
import org.webrtc.PeerConnection
import java.io.File
import java.io.RandomAccessFile
import java.security.MessageDigest
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.Executor
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

internal enum class CallEvent(val wire: String) {
    START("call.start"), ACTIVE("call.active"), HELD("call.held"), END("call.end"),
    ICE("ice.state"), RESTART("ice.restart"), SINK("sink.attached"),
    QUALITY("call.quality"), TX("tx.window")
}

/** A single allowlist for the local journal. Never stringify a protobuf or RTCStats object. */
internal object CallRecord {
    private val phases = setOf("dialing", "ringing", "active", "held", "ended")
    private const val ENDPOINT = "(?:host|srflx|prflx|relay)/(?:udp|tcp)"
    private val pair = Regex("$ENDPOINT->$ENDPOINT")

    fun trace(callId: String): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(callId.toByteArray(Charsets.UTF_8))
        val hex = "0123456789abcdef"
        return buildString(24) {
            for (i in 0 until 12) {
                val byte = digest[i].toInt() and 255
                append(hex[byte ushr 4]).append(hex[byte and 15])
            }
        }
    }

    fun encode(
        ts: Long, callId: String, event: CallEvent, phase: String?,
        ice: PeerConnection.IceConnectionState?, quality: CallQuality?, tx: TxWindow?,
        netEq: NetEqWindow? = null, route: RouteDecision? = null
    ): String = buildString {
        append("{\"ts_ms\":").append(ts)
        append(",\"source\":\"android\",\"trace\":\"").append(trace(callId))
        append("\",\"event\":\"").append(event.wire).append('"')
        if (event == CallEvent.START) number("neteq_history_ms", ReceiveAudioPolicy.historyMs)
        if (phase in phases) append(",\"phase\":\"").append(phase).append('"')
        if (ice != null) append(",\"state\":\"").append(ice.name.lowercase()).append('"')
        if (quality != null && quality.callId == callId) {
            qualityFields(quality)
            if (event == CallEvent.QUALITY && netEq != null) {
                number("buffer_target_ms", netEq.targetMs)
                number("buffer_minimum_ms", netEq.minimumMs)
                number("inserted_samples_for_deceleration_delta", netEq.inserted)
                number("removed_samples_for_acceleration_delta", netEq.removed)
                number("packets_discarded_delta", netEq.discarded)
                number("concealed_samples_delta", netEq.concealed)
                number("total_samples_delta", netEq.total)
                if (netEq.firstMedia) append(",\"first_media_window\":true")
            }
        }
        if (tx != null) txFields(tx)
        if (route != null && tx != null) {
            number("route_decision_at_ms", route.atMs)
            number("route_decision", route.action.code)
            number("route_quiet_frames", route.quietFrames)
            append(",\"route_telephony\":").append(route.routed)
            route.silenced?.let { append(",\"route_client_silenced\":").append(it) }
        }
        append('}')
    }

    private fun StringBuilder.number(key: String, value: Number?) {
        if (value != null && value.toDouble().isFinite()) append(",\"").append(key).append("\":").append(value)
    }

    private fun StringBuilder.qualityFields(q: CallQuality) {
        if (q.hasTransport() && pair.matches(q.transport)) append(",\"transport\":\"").append(q.transport).append('"')
        if (q.hasRttMs()) number("rtt_ms", q.rttMs)
        if (q.hasJitterMs()) number("jitter_ms", q.jitterMs)
        if (q.hasPacketsReceived()) number("packets_received", q.packetsReceived)
        if (q.hasPacketsLost()) number("packets_lost", q.packetsLost)
        if (q.hasPacketsSent()) number("packets_sent", q.packetsSent)
        if (q.hasRemoteLost()) number("remote_lost", q.remoteLost)
        if (q.hasBufferMs()) number("buffer_ms", q.bufferMs)
        if (q.hasConcealmentPct()) number("concealment_pct", q.concealmentPct)
        if (q.hasQueueMs()) number("queue_ms", q.queueMs)
        if (q.hasDropped()) number("dropped", q.dropped)
        if (q.hasWriteErrors()) number("write_errors", q.writeErrors)
        if (q.hasTxQueueMs()) number("tx_queue_ms", q.txQueueMs)
        if (q.hasTxDropped()) number("tx_dropped", q.txDropped)
        if (q.hasRxErrors()) number("rx_errors", q.rxErrors)
        if (q.hasRemoteRttMs()) number("remote_rtt_ms", q.remoteRttMs)
        if (q.hasStreamEpoch()) number("stream_epoch", q.streamEpoch)
        if (q.hasOutboundEpoch()) number("outbound_epoch", q.outboundEpoch)
        if (q.hasRouteSwitches()) number("route_switches", q.routeSwitches)
        if (q.hasRouteSwitchMaxMs()) number("route_switch_max_ms", q.routeSwitchMaxMs)
        if (q.hasTxWriteMaxMs()) number("tx_write_max_ms", q.txWriteMaxMs)
        if (q.hasRxGapMs()) number("rx_gap_ms", q.rxGapMs)
        if (q.hasRxFillFrames()) number("rx_fill_frames", q.rxFillFrames)
        if (q.hasTxSkipped()) number("tx_skipped", q.txSkipped)
    }

    private fun StringBuilder.txFields(tx: TxWindow) {
        append(",\"stage\":\"").append(tx.stage.name.lowercase()).append('"')
        number("window_ms", tx.windowMs)
        number("active_ms", tx.activeMs)
        number("tx_track_epoch", tx.trackEpoch)
        number("tx_rate_hz", tx.sampleRate)
        number("tx_underruns", tx.underruns)
        number("tx_underrun_delta", tx.delta)
        number("sink_callbacks", tx.sink?.count)
        number("sink_gap_max_ms", tx.sink?.maxGapMs)
        number("tx_frames", tx.frames?.count)
        number("tx_feed_gap_max_ms", tx.frames?.maxGapMs)
        number("tx_writes", tx.writes?.count)
        number("tx_write_gap_max_ms", tx.writes?.maxGapMs)
        number("tx_no_tap_ms", tx.unavailableMs)
    }
}

/** Serial writer only. File names are UTC hour numbers and segment indices, never IDs. */
internal class CallLogFiles(
    private val directory: File,
    private val maxBytes: Long = 8L * 1024 * 1024,
    private val segmentBytes: Long = 128L * 1024
) {
    private val segment = Regex("""(\d+)-(\d+)\.jsonl""")
    private val hourMs = 3_600_000L

    fun maintain(nowMs: Long, line: String? = null) {
        if (!directory.isDirectory && !directory.mkdirs()) return
        val hour = nowMs / hourMs
        val files = directory.listFiles()?.filter { segment.matches(it.name) && it.isFile }
            ?.sortedWith(compareBy({ it.name.substringBefore('-').toLong() },
                { it.name.substringAfter('-').substringBefore('.').toLong() })) ?: return
        // A kill mid-write must not join a partial row to the next record,
        // even if the process restarts in a different hour or at a size limit.
        files.lastOrNull()?.let { last ->
            RandomAccessFile(last, "rw").use { file ->
                var end = file.length()
                while (end > 0) {
                    file.seek(end - 1)
                    if (file.read() == 10) break
                    end--
                }
                if (end < file.length()) file.setLength(end)
            }
        }
        var size = files.sumOf { it.length() }
        val bytes = line?.plus('\n')?.toByteArray(Charsets.UTF_8)
        val add = bytes?.size?.toLong() ?: 0L
        if (add > minOf(maxBytes, segmentBytes)) return
        var current: File? = null
        for (file in files) {
            val bucket = file.name.substringBefore('-').toLong()
            if (bucket <= hour - 7 * 24 || bucket > hour || size + add > maxBytes) {
                val length = file.length()
                if (file.delete()) size -= length
            } else if (bucket == hour) current = file
        }
        if (bytes == null || size + add > maxBytes) return
        val previous = current
        val next = if (previous != null && previous.length() + add <= segmentBytes) previous else {
            val index = previous?.name?.substringAfter('-')?.substringBefore('.')?.toLong()?.plus(1) ?: 0
            File(directory, "$hour-$index.jsonl")
        }
        next.appendBytes(bytes)
    }
}

internal class CallJournal(
    directory: () -> File,
    private val executor: Executor = writer
) {
    constructor(context: Context) : this({
        File((context.createDeviceProtectedStorageContext() ?: context).noBackupFilesDir, "call-quality")
    })

    private val files by lazy { CallLogFiles(directory()) }

    private companion object {
        // Never run work on the caller, even when the disk stalls or the queue fills.
        val writer = ThreadPoolExecutor(
            1, 1, 30, TimeUnit.SECONDS, ArrayBlockingQueue(128),
            { task -> Thread(task, "CallQualityLog").apply { isDaemon = true } },
            ThreadPoolExecutor.DiscardPolicy()
        ).apply { allowCoreThreadTimeOut(true) }
    }

    private fun submit(action: () -> Unit) {
        runCatching { executor.execute { runCatching(action) } }
    }

    fun prune() = submit { files.maintain(System.currentTimeMillis()) }

    fun record(
        id: String, event: CallEvent, phase: String? = null, ice: PeerConnection.IceConnectionState? = null,
        quality: CallQuality? = null, tx: TxWindow? = null, netEq: NetEqWindow? = null,
        route: RouteDecision? = null
    ) {
        if (id.isBlank()) return
        val ts = System.currentTimeMillis()
        submit {
            val line = CallRecord.encode(ts, id, event, phase, ice, quality, tx, netEq, route)
            files.maintain(System.currentTimeMillis(), line)
        }
    }
}
