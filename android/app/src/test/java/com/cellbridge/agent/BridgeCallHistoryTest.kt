package com.cellbridge.agent

import com.cellbridge.agent.service.BridgeCallHistory
import com.cellbridge.agent.telecom.BridgeInCallService
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

class BridgeCallHistoryTest {
    private val calls = BridgeCallHistory()

    @After
    fun cleanUp() = BridgeInCallService.clearPendingOutboundCall()

    @Test
    fun earlyIceIsAllowedButCancelledDialIsNeverReplayed() {
        assertTrue(calls.acceptsIce("early"))
        assertFalse(calls.end("early"))
        assertFalse(calls.acceptsIce("early"))
        assertFalse(calls.begin("early"))
        assertTrue(calls.begin("next"))
        assertTrue(calls.acceptsIce("next"))
        assertFalse(calls.isNew("next"))
    }

    @Test
    fun onlyCurrentCallOwnsControlsAndMedia() {
        assertTrue(calls.begin("active"))
        for (id in listOf("", " ", "unrelated", "busy")) {
            assertFalse(calls.owns(id))
            assertFalse(calls.end(id))
            assertTrue(calls.owns("active"))
        }
        assertTrue(calls.end("active"))
        assertFalse(calls.end("active"))
        assertFalse(calls.begin("active"))
        assertFalse(calls.begin("busy"))
        assertFalse(calls.acceptsIce(" "))
        assertFalse(calls.begin(""))
    }

    private class Incoming(private val history: BridgeCallHistory) {
        val events = mutableListOf<String>()
        val queue = ArrayDeque<() -> Unit>()
        var ringing = true
        var prepare: () -> Boolean = { true }
        var recheck: () -> Boolean = { true }
        var submit: () -> Boolean = { true }

        fun answer(id: String) = history.requestAnswer(
            id,
            ringing = { ringing },
            prepare = { events.add("prepare $it"); prepare() },
            enqueue = { queue.addLast(it) },
            recheck = { events.add("recheck $it"); recheck() },
            submit = { events.add("submit $it"); submit() },
            failed = { failedId, _ ->
                events.add("failed $failedId")
                history.end(failedId)
            }
        )

        fun drain() {
            while (queue.isNotEmpty()) queue.removeFirst().invoke()
        }
    }

    @Test
    fun onlyOwnedRingingCallsPrepareAndSubmitOnceEvenBeforeTelecomChangesState() {
        val incoming = Incoming(calls)
        assertTrue(calls.begin("in"))
        incoming.answer("")
        incoming.answer("stale")
        incoming.ringing = false
        incoming.answer("in")
        assertTrue(incoming.events.isEmpty())
        incoming.ringing = true
        incoming.answer("in")
        incoming.answer("in")
        assertEquals(listOf("prepare in"), incoming.events)
        assertFalse(calls.end("other"))
        incoming.drain()
        incoming.answer("in")
        incoming.drain()
        assertEquals(listOf("prepare in", "recheck in", "submit in"), incoming.events)
        assertTrue(calls.owns("in"))
    }

    @Test
    fun cancellationQueuedDuringSetupWinsEvenIfTheNextCallHasAlreadyStarted() {
        val incoming = Incoming(calls)
        assertTrue(calls.begin("in"))
        incoming.prepare = {
            incoming.queue.addLast {
                assertTrue(calls.end("in"))
                assertTrue(calls.begin("next"))
                incoming.prepare = { true }
                incoming.answer("next")
            }
            true
        }
        incoming.answer("in")
        incoming.drain()
        assertEquals(listOf("prepare in", "prepare next", "recheck next", "submit next"), incoming.events)
        assertTrue(calls.owns("next"))
    }

    @Test
    fun expiredIdReuseCannotReviveAQueuedAnswer() {
        val history = BridgeCallHistory(capacity = 1)
        val incoming = Incoming(history)
        assertTrue(history.begin("in"))
        incoming.answer("in")
        assertTrue(history.end("in"))
        assertFalse(history.end("unrelated"))
        assertTrue(history.begin("in"))
        incoming.answer("in")
        incoming.drain()
        assertEquals(listOf("prepare in", "prepare in", "recheck in", "submit in"), incoming.events)
    }

    @Test
    fun removalOrHandsetAnswerDuringSetupSkipsSubmissionAndFailureDisconnect() {
        val incoming = Incoming(calls)
        assertTrue(calls.begin("in"))
        incoming.answer("in")
        incoming.ringing = false
        incoming.drain()
        assertEquals(listOf("prepare in"), incoming.events)
        assertTrue(calls.end("in"))
        assertTrue(calls.begin("next"))
        incoming.ringing = true
        incoming.recheck = { incoming.ringing = false; true }
        incoming.answer("next")
        incoming.drain()
        assertEquals(listOf("prepare in", "prepare next", "recheck next"), incoming.events)
    }

    @Test
    fun anyAnswerFailureEndsOnlyTheStillRingingOwnerAndAllowsTheNextCall() {
        for (stage in listOf("prepare", "recheck", "submit")) {
            val incoming = Incoming(calls)
            assertTrue(calls.begin(stage))
            incoming.prepare = { stage != "prepare" }
            incoming.recheck = { if (stage == "recheck") error("HAL unavailable") else true }
            incoming.submit = { false }
            incoming.answer(stage)
            incoming.drain()
            assertEquals(listOf("$stage $stage", "failed $stage"), incoming.events.takeLast(2))
            assertTrue(calls.isEnded(stage))
            assertNull(calls.activeId)
        }
    }

    @Test
    fun onlyOldestCompletedIdExpiresAtCapacity() {
        val history = BridgeCallHistory(2)
        for (id in listOf("first", "failed", "cancelled")) {
            assertTrue(history.begin(id))
            assertTrue(history.end(id))
            assertFalse(history.begin(id))
        }
        assertTrue(history.isNew("first"))
        assertFalse(history.isNew("failed"))
        assertFalse(history.isNew("cancelled"))
    }

    @Test
    fun cancellationBeforeTelecomAddKeepsOriginalPendingOwner() {
        assertTrue(calls.begin("out"))
        assertTrue(BridgeInCallService.registerPendingOutboundCall("out", "10010"))
        assertTrue(calls.end("out"))
        assertFalse(BridgeInCallService.registerPendingOutboundCall("other", "10010"))
        BridgeInCallService.clearPendingOutboundCall("other")
        assertNull(BridgeInCallService.consumeMatchingPendingOutboundCallId("10010", marker = "other"))
        val matched = BridgeInCallService.consumeMatchingPendingOutboundCallId("Unknown", marker = "out")
        assertEquals("out", matched)
        assertTrue(calls.isEnded(requireNotNull(matched)))
        assertFalse(calls.end("out"))
        assertNull(BridgeInCallService.consumeMatchingPendingOutboundCallId("10010", marker = "out"))
        assertFalse(calls.begin("out"))
    }

    @Test
    fun missingExtrasCanStillMatchHiddenNumberButSharedSuffixCannotStealCall() {
        assertTrue(BridgeInCallService.registerPendingOutboundCall("out", "+86 13800138000"))
        assertNull(BridgeInCallService.consumeMatchingPendingOutboundCallId("13900138000"))
        assertEquals("out", BridgeInCallService.consumeMatchingPendingOutboundCallId("Unknown"))
    }

    @Test
    fun onlyOneMatchingTelecomCallbackCanConsumePendingDial() {
        assertTrue(BridgeInCallService.registerPendingOutboundCall("out", "10010"))
        val pool = Executors.newFixedThreadPool(2)
        val start = CountDownLatch(1)
        try {
            val contenders = List(2) {
                pool.submit<String?> {
                    start.await()
                    BridgeInCallService.consumeMatchingPendingOutboundCallId("10010")
                }
            }
            start.countDown()
            assertEquals(listOf("out"), contenders.mapNotNull { it.get(2, TimeUnit.SECONDS) })
        } finally {
            pool.shutdownNow()
        }
    }
}
