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
