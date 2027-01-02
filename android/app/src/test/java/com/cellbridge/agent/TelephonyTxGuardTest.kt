package com.cellbridge.agent

import com.cellbridge.agent.audio.TelephonyTxGuard
import com.cellbridge.agent.audio.onlyTelephonyOutputs
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class TelephonyTxGuardTest {
    private var now = 0L
    private val guard = TelephonyTxGuard { now }
    private var current = Any()
    private var routed = true
    private val events = mutableListOf<String>()

    private fun write(
        track: Any = current,
        route: () -> Boolean = { routed },
        submit: () -> Boolean = { true }
    ) = guard.writeIfRouted(
        track,
        current = { current === track },
        routed = route,
        discard = { events += "discard" },
        repair = { events += "repair" },
        submit = { events += "write"; submit() }
    )

    @Test fun rejectUnknownAndMixedOutputsEvenWhenModemIsFirst() {
        fun allowed(devices: List<String?>?) = onlyTelephonyOutputs(devices) { it == "modem" }
        assertTrue(allowed(listOf("modem")))
        assertFalse(allowed(null))
        assertFalse(allowed(emptyList()))
        assertFalse(allowed(listOf(null)))
        assertFalse(allowed(listOf("earpiece")))
        assertFalse(allowed(listOf("modem", "speaker")))
        assertFalse(allowed(listOf("bluetooth", "modem")))
    }

    @Test fun lossDiscardsBufferedSpeechAndOnlyANewTrackMayWrite() {
        assertTrue(write())
        routed = false
        assertFalse(write())
        routed = true
        assertFalse(write())
        val old = current
        current = Any()
        assertFalse(write(old))
        assertTrue(write())
        assertEquals(listOf("write", "discard", "repair", "write"), events)
    }

    @Test fun rebindOvertakingRouteQueryDoesNotWriteOrRepairStaleTrack() {
        assertFalse(write(route = { current = Any(); true }))
        assertTrue(events.isEmpty())
    }

    @Test fun nativeRouteFailureFailsClosedAndRetriesAreBounded() {
        assertFalse(write(route = { error("device invalidated") }))
        repeat(24) {
            now += 20L
            assertFalse(write())
        }
        assertEquals(listOf("discard", "repair"), events)
        now = 500L
        assertFalse(write())
        assertEquals(listOf("discard", "repair", "repair"), events)
    }

    @Test fun shortWriteOrDeadObjectCannotReplayTheFrame() {
        assertFalse(write { false })
        current = Any()
        now = 750L
        assertFalse(write { error("dead track") })
        assertEquals(listOf("write", "discard", "repair", "write", "discard", "repair"), events)
    }

    @Test fun teardownDuringWriteOwnsTheOldTrack() {
        assertFalse(write { current = Any(); false })
        assertEquals(listOf("write"), events)
    }
}
