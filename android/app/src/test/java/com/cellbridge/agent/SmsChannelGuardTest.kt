package com.cellbridge.agent

import com.cellbridge.agent.config.InboxChannel
import com.cellbridge.agent.config.reconcileInbox
import org.junit.Assert.*
import org.junit.Test

class SmsChannelGuardTest {
    private val original = InboxChannel(10124, 4, false)
    private val muted = original.copy(importance = 0, userSet = true)
    private var backup: InboxChannel? = null
    private var overridden = false
    private fun save(value: InboxChannel?, manual: Boolean): Boolean {
        backup = value
        overridden = manual
        return true
    }

    @Test fun disableRestoresExactImportanceAndLockAfterRestart() {
        for (level in 1..5) for (userSet in listOf(false, true)) {
            val before = original.copy(importance = level, userSet = userSet)
            assertTrue(reconcileInbox(true, null, before, false, ::save) {
                assertEquals(before, backup)
                assertEquals(muted, it)
                it
            })
            val stored = InboxChannel.parse(requireNotNull(backup).encode())
            assertTrue(reconcileInbox(true, stored, muted, true, ::save) { error("already muted") })
            assertTrue(reconcileInbox(false, stored, muted, true, ::save) {
                assertEquals(before, it)
                it
            })
            assertNull(backup)
        }
    }

    @Test fun existingBlockAndExternalChangesAreNeverOverwritten() {
        assertTrue(reconcileInbox(true, null, muted, false, ::save) { error("user block") })
        assertNull(backup)
        assertTrue(reconcileInbox(false, null, muted, false, ::save) { error("unowned") })
        assertFalse(reconcileInbox(true, original, original, true, ::save) { error("manual re-enable") })
        assertTrue(overridden)
        assertTrue(reconcileInbox(false, original, original.copy(importance = 2), true, ::save) { error("user choice") })
        assertNull(backup)
    }

    @Test fun failedWritesKeepRecoveryAndWrongUidNeverReceivesRestore() {
        assertFalse(reconcileInbox(true, null, original, false, { _, _ -> false }) { error("no backup") })
        assertFalse(reconcileInbox(true, null, original, false, ::save) { null })
        assertEquals(original, backup)
        assertTrue(reconcileInbox(true, backup, original, false, ::save) { it })
        assertFalse(reconcileInbox(false, backup, muted.copy(uid = 10235), true, ::save) { error("wrong uid") })
        assertFalse(reconcileInbox(false, backup, muted, true, ::save) { it.copy(userSet = true) })
        assertEquals(original, backup)
    }

    @Test fun rejectMalformedOrOtherUserState() {
        for (bad in listOf("1000,4,true", "1010124,4,false", "10124,6,true", "10124,4,f", "10124,3,true,0")) {
            assertTrue(runCatching { InboxChannel.parse(bad) }.isFailure)
        }
    }
}
