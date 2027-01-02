package com.cellbridge.agent

import com.cellbridge.agent.sms.InboxRow
import com.cellbridge.agent.sms.MessagesThread
import com.cellbridge.agent.sms.canMarkConversation
import com.cellbridge.agent.sms.sameSmsSender
import org.junit.Assert.*
import org.junit.Test

class GatewaySmsReadsTest {
    private val first = InboxRow(1, 11, 1000)
    private val second = InboxRow(2, 11, 1500)
    private val both = setOf(first, second)
    private val snapshot = MessagesThread(3, 40, 2, 1500)

    @Test fun waitsForEveryReceiptRegardlessOfOrder() {
        assertFalse(canMarkConversation(setOf(second), both, snapshot))
        assertFalse(canMarkConversation(setOf(first), both, snapshot))
        assertTrue(canMarkConversation(setOf(second, first), both, snapshot))
    }

    @Test fun singleSmsCanBeClearedWithoutChangingOtherThreads() {
        val app = snapshot.copy(unread = 1)
        assertTrue(canMarkConversation(setOf(second, first.copy(thread = 42)), setOf(second), app))
        assertFalse(canMarkConversation(setOf(second.copy(thread = 42)), setOf(second), app))
        assertFalse(canMarkConversation(setOf(second.copy(date = 1499)), setOf(second), app))
    }

    @Test fun rejectRacingInboxChangesReusedIdsOrExtraNativeMessages() {
        assertFalse(canMarkConversation(both, both, snapshot.copy(date = 1501)))
        assertFalse(canMarkConversation(both, both, snapshot.copy(unread = 3)))
        assertFalse(canMarkConversation(both, both, snapshot.copy(unread = 1)))
        assertFalse(canMarkConversation(both, emptySet(), snapshot.copy(unread = 0)))
        val mixed = setOf(first, second.copy(thread = 12))
        assertFalse(canMarkConversation(mixed, mixed, snapshot))
    }

    @Test fun onlyOneWellFormedNativeResultIsAccepted() {
        val text = "Row: 0 _id=3, message_id=40, custom_unread_count=2, sort_timestamp=1500"
        assertEquals(snapshot, MessagesThread.parse(text))
        for (bad in listOf("", "No result found.", "$text\n$text", "$text;", text.replace("=40", "=0"),
            text.replace("=40", "=3000000000"), text.replace("=40", "=-1"))) {
            assertNull(MessagesThread.parse(bad))
        }
    }

    @Test fun exactLocalMatchBeforeClosingAConversation() {
        assertTrue(sameSmsSender("+86 100-00", "10000"))
        assertFalse(sameSmsSender("ServiceA123", "ServiceB123"))
        assertFalse(sameSmsSender("", ""))
        assertFalse(sameSmsSender("+1 10000", "10000"))
    }
}
