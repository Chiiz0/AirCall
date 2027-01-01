package com.cellbridge.agent

import com.cellbridge.agent.config.QuietAction
import com.cellbridge.agent.config.QuietBackup
import com.cellbridge.agent.config.transitionCallVibration
import com.cellbridge.agent.service.GatewayNotificationState
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class QuietGatewayTest {
    private class Device(var live: Int?) {
        var saved: QuietBackup? = null
        var writable = true
        var writes = 0

        fun change(action: QuietAction) = transitionCallVibration(action, saved, { live }, { saved = it; true }) {
            if (!writable) throw SecurityException()
            live = it
            writes++
        }
    }

    @Test
    fun vibrationSurvivesRestartsAndNormalShutdown() {
        val d = Device(1)
        assertTrue(d.change(QuietAction.ENABLE))
        assertEquals(0, d.live)
        repeat(2) { assertTrue(d.change(QuietAction.RESUME)) }
        assertEquals(1, d.writes)
        assertTrue(d.change(QuietAction.SUSPEND))
        assertEquals(1, d.live)
        assertTrue(d.change(QuietAction.RESUME))
        assertEquals(0, d.live)
        assertTrue(d.change(QuietAction.DISABLE))
        assertEquals(1, d.live)
        assertNull(d.saved)
    }

    @Test
    fun noWritesToUnknownValuesOrAlreadyQuietSettings() {
        assertFalse(Device(null).change(QuietAction.ENABLE))
        assertFalse(Device(2).change(QuietAction.ENABLE))
        assertFalse(Device(-1).change(QuietAction.ENABLE))
        val d = Device(0)
        assertTrue(d.change(QuietAction.ENABLE))
        assertTrue(d.change(QuietAction.DISABLE))
        assertEquals(0, d.writes)
        assertNull(d.saved)
    }

    @Test
    fun respectIndependentChangesDuringAndBetweenSessions() {
        for (action in listOf(QuietAction.RESUME, QuietAction.SUSPEND, QuietAction.DISABLE)) {
            val d = Device(1)
            d.change(QuietAction.ENABLE)
            if (action == QuietAction.RESUME) d.change(QuietAction.SUSPEND)
            val manual = if (action == QuietAction.RESUME) 0 else 1
            d.live = manual
            assertTrue(d.change(action))
            assertEquals(manual, d.live)
            assertNull(d.saved)
        }
    }

    @Test
    fun permissionFailureDoesNotReportSuccessOrLoseRestoreData() {
        val d = Device(1)
        d.writable = false
        assertFalse(d.change(QuietAction.ENABLE))
        assertNull(d.saved)
        d.writable = true
        assertTrue(d.change(QuietAction.ENABLE))
        d.writable = false
        assertFalse(d.change(QuietAction.DISABLE))
        assertEquals(1, d.saved?.original)
    }

    @Test
    fun foregroundOnlyPostsSuccessfulChangesAndRetriesRejections() {
        val state = GatewayNotificationState("start")
        val events = mutableListOf<String>()
        fun promote(call: Boolean) {
            state.promote(call) { active, text -> events.add("$active/$text") }.getOrThrow()
        }

        promote(false)
        assertTrue(state.promote(true) { _, _ -> throw SecurityException() }.isFailure)
        assertTrue(state.update("online") { throw SecurityException() }.isFailure)
        repeat(2) { state.update("online") { events.add(it) }.getOrThrow() }
        repeat(4) { promote(true) }
        repeat(2) { promote(false) }
        assertEquals(listOf("false/start", "online", "true/online", "false/online"), events)
    }
}
