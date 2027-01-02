package com.cellbridge.agent.hardware

/** A zero dBm field means unavailable on the wire, never a made-up measurement. */
internal data class SimSignal(val dbm: Int, val level: Int) {
    companion object {
        val UNKNOWN = SimSignal(0, 0)
        val VALID_DBM = -156..-31 // CellSignalStrengthNr.getSsRsrp

        fun nrThresholds(parameters: Int?, values: IntArray?): IntArray? {
            if (parameters != 1 || values == null || values.size != 4) return null
            // CarrierConfigManager.KEY_5G_NR_SSRSRP_THRESHOLDS_INT_ARRAY
            if (values.any { it !in -140..-44 } || (1..3).any { values[it] <= values[it - 1] }) return null
            return values
        }

        fun fromNr(ssRsrp: Int, thresholds: IntArray?): SimSignal? {
            if (ssRsrp !in VALID_DBM || thresholds == null) return null
            return SimSignal(ssRsrp, thresholds.count { ssRsrp >= it })
        }
    }
}
