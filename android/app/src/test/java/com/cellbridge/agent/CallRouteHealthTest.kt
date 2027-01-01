package com.cellbridge.agent

import com.cellbridge.agent.audio.CallRouteHealth
import com.cellbridge.agent.audio.CallRoutePolicy
import com.cellbridge.agent.audio.CellularPhase
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.atomic.AtomicLong
import kotlin.concurrent.thread

class CallRouteHealthTest {
    @Test fun onlyValidatedAutomaticPredialDefersTelephonyTx() {
        for (phase in CellularPhase.values()) {
            val early = phase == CellularPhase.DIALING || phase == CellularPhase.RINGING
            assertEquals(early, CallRoutePolicy.deferRedirectTx("PHB110", true, false, phase))
            assertFalse(CallRoutePolicy.deferRedirectTx("PHB110", false, false, phase))
            assertFalse(CallRoutePolicy.deferRedirectTx("PHB110", true, true, phase))
            assertFalse(CallRoutePolicy.deferRedirectTx("Pixel 9", true, false, phase))
        }
    }

    @Test fun onlyConnectedPhaseCanWrite() {
        assertEquals(listOf("active"), CellularPhase.values().filter { it.canSend }.map { it.wire })
        assertEquals(setOf("active", "ringing", "held", "ended", "dialing"),
            CellularPhase.values().map { it.wire }.toSet())
    }

    @Test fun keepSignallingSubmixDuringAnswerOnlyOnAffectedHandset() {
        assertTrue(CallRoutePolicy.retainSignallingRoute("phb110"))
        assertFalse(CallRoutePolicy.retainSignallingRoute("other"))
    }

    @Test fun onePlusDoesNotOpenRecognitionEvenAsFallback() {
        assertFalse(CallRoutePolicy.allowPinnedRecognition("PHB110"))
        assertTrue(CallRoutePolicy.allowPinnedRecognition("other"))
    }

    @Test fun countsRepairsIncludingErrorsAndPreservesReturnValues() {
        var clock = 0L
        val routes = CallRouteHealth { clock }
        assertEquals(0, routes.switches)
        assertEquals(0, routes.maxMs)
        assertTrue(routes.repair { clock += 122_000_000L; true })
        assertFalse(routes.repair { clock += 32_000_000L; false })
        assertEquals(2, routes.switches)
        assertEquals(122, routes.maxMs)
        assertTrue(runCatching {
            routes.repair { clock += 1_217_000_000L; error("route invalidated") }
        }.isFailure)
        assertEquals(3, routes.switches)
        assertEquals(1_217, routes.maxMs)
    }

    @Test fun auditTracksOnlyOwnedInputsAndForgetsObsoleteSessions() {
        val first = CallRouteHealth()
        first.observeInput(0)
        assertFalse(first.hasInputs())
        repeat(40) { first.observeInput(it + 1) }
        assertFalse(first.ownsInput(1))
        assertTrue(first.ownsInput(40))
        assertFalse(CallRouteHealth().ownsInput(40))
    }

    @Test fun overlappingRepairsAreAccountedOnceAndDoNotLeakIntoNextCall() {
        val now = AtomicLong()
        val prior = CallRouteHealth(now::get)
        val next = CallRouteHealth(now::get)
        val workers = List(3) {
            thread { repeat(100) { prior.repair { now.addAndGet(1_000_000L) } } }
        }
        workers.forEach { it.join() }
        assertTrue(prior.maxMs >= 1)
        assertEquals(300, prior.switches)
        assertEquals(0, next.switches)
        assertEquals(0, next.maxMs)
    }
}
