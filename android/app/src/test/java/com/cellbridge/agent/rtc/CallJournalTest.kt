package com.cellbridge.agent.rtc

import com.cellbridge.agent.audio.RouteDecision
import com.cellbridge.agent.proto.v1.CallQuality
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.webrtc.PeerConnection
import java.io.File
import java.util.concurrent.Executor

class CallJournalTest {
    @get:Rule val tmp = TemporaryFolder()
    private val hour = 3_600_000L

    @Test fun watchdogDecisionIsNumericAndUnobservedSilencingIsOmitted() {
        val window = TxWindows(0).sample(1_000_000L, null, CallEvent.ACTIVE)
        val state = RouteDecision(RouteDecision.Action.DIRECT_RX, 100, true, null, 90)
        fun row(decision: RouteDecision?) = CallRecord.encode(
            100, "private-call", CallEvent.TX, "active", null, null, window, route = decision
        )
        val line = row(state)
        assertTrue(line.contains("\"route_decision_at_ms\":90,\"route_decision\":3"))
        assertTrue(line.contains("\"route_quiet_frames\":100,\"route_telephony\":true"))
        assertFalse(line.contains("route_client_silenced"))
        assertFalse(line.contains("private-call"))
        assertFalse(row(null).contains("route_decision"))
        assertTrue(row(state.copy(silenced = false)).contains("\"route_client_silenced\":false"))
    }

    @Test fun traceIsTruncatedSha256OfExactUtf8AndNoUntrustedStringsSurvive() {
        val id = "Abc-通话-1"
        assertEquals("bfa4aa5d7be2246292fab93b", CallRecord.trace(id))
        assertNotEquals(CallRecord.trace(id), CallRecord.trace(id.lowercase()))
        val secret = "100086\",\"address\":\"192.0.2.8\npassword"
        val q = CallQuality.newBuilder().setCallId(id).setSource(secret).setPhase(secret)
            .setTransport("host/udp->relay/udp$secret").setRttMs(0).setPacketsSent(15)
            .setConcealmentPct(Double.NaN).build()
        val line = CallRecord.encode(1234, id, CallEvent.QUALITY, secret, null, q, null)
        assertEquals(
            """{"ts_ms":1234,"source":"android","trace":"bfa4aa5d7be2246292fab93b","event":"call.quality","rtt_ms":0,"packets_sent":15}""",
            line
        )
        val wrong = CallRecord.encode(1, "other", CallEvent.QUALITY, "active", null, q, null)
        assertFalse(wrong.contains("packets_sent"))
    }

    @Test fun whitelistKeepsKnownTransportAndPhaseAndPresentFieldsOnly() {
        val q = CallQuality.newBuilder().setCallId("a").setTransport("relay/udp->host/tcp")
            .setPhase("active").setTxSkipped(0).setTxWriteMaxMs(26).setConcealmentPct(0.5).build()
        val line = CallRecord.encode(1, "a", CallEvent.QUALITY, q.phase, null, q, null)
        assertTrue(line.contains("\"phase\":\"active\""))
        assertTrue(line.contains("\"transport\":\"relay/udp->host/tcp\""))
        assertTrue(line.contains("\"tx_skipped\":0"))
        assertTrue(line.contains("\"tx_write_max_ms\":26"))
        assertTrue(line.contains("\"concealment_pct\":0.5"))
        assertFalse(line.contains("packets_lost"))
        val ice = CallRecord.encode(1, "a", CallEvent.ICE, "held",
            PeerConnection.IceConnectionState.DISCONNECTED, null, null)
        assertTrue(ice.endsWith("\"state\":\"disconnected\"}"))
    }

    @Test fun timeAndByteRotationSurviveNewWriterAndLeaveOtherFilesAlone() {
        val dir = tmp.newFolder()
        val unrelated = File(dir, "keep.txt").apply { writeText("other") }
        val first = CallLogFiles(dir, maxBytes = 12, segmentBytes = 6)
        first.maintain(0, "aa")
        first.maintain(1, "bb")
        first.maintain(2, "cc")
        assertEquals("aa\nbb\n", File(dir, "0-0.jsonl").readText())
        assertEquals("cc\n", File(dir, "0-1.jsonl").readText())
        val again = CallLogFiles(dir, maxBytes = 12, segmentBytes = 6)
        again.maintain(hour, "dd")
        again.maintain(hour + 1, "ee")
        assertFalse(File(dir, "0-0.jsonl").exists())
        assertEquals("dd\nee\n", File(dir, "1-0.jsonl").readText())
        again.maintain(168 * hour)
        assertFalse(File(dir, "0-1.jsonl").exists())
        assertTrue(File(dir, "1-0.jsonl").exists())
        again.maintain(169 * hour)
        assertEquals(listOf(unrelated), dir.listFiles()!!.toList())
    }

    @Test fun truncatedLastLineCannotConsumeNextProcessFirstRecord() {
        val dir = tmp.newFolder()
        val file = File(dir, "2-0.jsonl").apply { writeText("{}\n{\"ts_ms\":") }
        CallLogFiles(dir).maintain(2 * hour, "{\"ts_ms\":1}")
        assertEquals("{}\n{\"ts_ms\":1}\n", file.readText())
        file.appendText("{\"interrupted")
        CallLogFiles(dir).maintain(3 * hour, "{}")
        assertEquals("{}\n{\"ts_ms\":1}\n", file.readText())
        assertEquals("{}\n", File(dir, "3-0.jsonl").readText())
    }

    @Test fun schedulingAndStorageFailuresStayLocalAndNoWorkRunsBeforeExecutor() {
        val tasks = mutableListOf<Runnable>()
        val dir = tmp.newFolder()
        val journal = CallJournal({ dir }, Executor { tasks.add(it) })
        journal.record("", CallEvent.START)
        journal.record("private-id", CallEvent.START)
        journal.record("private-id", CallEvent.END, "ended")
        assertEquals(2, tasks.size)
        assertTrue(dir.listFiles()!!.isEmpty())
        tasks.forEach { it.run() }
        val rows = dir.listFiles()!!.flatMap { it.readLines() }
        assertEquals(2, rows.size)
        assertTrue(rows.all { !it.contains("private-id") })
        assertTrue(rows.any { it.contains("call.end") })
        CallJournal({ error("private storage unavailable") }, Executor { it.run() }).record("a", CallEvent.START)
        CallJournal({ dir }, Executor { error("queue closed") }).record("a", CallEvent.END)
    }
}
