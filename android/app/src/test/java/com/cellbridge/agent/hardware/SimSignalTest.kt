package com.cellbridge.agent.hardware

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class SimSignalTest {
    private val thresholds = intArrayOf(-128, -118, -108, -98)

    @Test fun usesTheSubscriptionsOwnThresholdsAndTheMeasuredRsrp() {
        val first = SimSignal.nrThresholds(1, intArrayOf(-110, -90, -80, -65))
        val second = SimSignal.nrThresholds(1, thresholds)
        assertEquals(SimSignal(-99, 1), SimSignal.fromNr(-99, first))
        assertEquals(SimSignal(-99, 3), SimSignal.fromNr(-99, second))
        assertEquals(SimSignal(-99, 1), SimSignal.fromNr(-99, first))
    }

    @Test fun eachLowerBoundIsInclusiveAndWeakSignalsCanHaveZeroBars() {
        thresholds.forEachIndexed { index, threshold ->
            assertEquals(index, SimSignal.fromNr(threshold - 1, thresholds)?.level)
            assertEquals(index + 1, SimSignal.fromNr(threshold, thresholds)?.level)
        }
        assertEquals(SimSignal(-156, 0), SimSignal.fromNr(-156, thresholds))
        assertEquals(SimSignal(-31, 4), SimSignal.fromNr(-31, thresholds))
    }

    @Test fun missingOrMalformedCarrierRulesNeverOverrideTheSystemLevel() {
        for (parameters in listOf(null, 0, 2, 3, 4, 5, 7)) {
            assertNull(SimSignal.nrThresholds(parameters, thresholds))
        }
        for (values in listOf(null, intArrayOf(), intArrayOf(-120, -110, -100),
            intArrayOf(-130, -120, -110, -100, -90), intArrayOf(-141, -110, -100, -90),
            intArrayOf(-120, -110, -100, -43), intArrayOf(-120, -110, -110, -90),
            intArrayOf(-100, -110, -120, -130))) {
            assertNull(SimSignal.nrThresholds(1, values))
        }
        assertNull(SimSignal.fromNr(-99, null))
    }

    @Test fun unavailableMeasurementsAreNeverSynthesized() {
        for (rsrp in listOf(Int.MAX_VALUE, Int.MIN_VALUE, -157, -30, 0)) {
            assertNull(SimSignal.fromNr(rsrp, thresholds))
        }
        assertEquals(SimSignal(0, 0), SimSignal.UNKNOWN)
    }
}
