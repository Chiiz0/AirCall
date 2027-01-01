package com.cellbridge.agent.hardware

import android.os.Build

/**
 * Runtime hardware & ROM fingerprint helper across Qualcomm Snapdragon, MediaTek Dimensity,
 * Google Tensor, and Samsung Exynos Android 13+ devices.
 */
object DeviceProfile {

    val manufacturer: String
        get() = Build.MANUFACTURER.orEmpty().trim()

    val brand: String
        get() = Build.BRAND.orEmpty().trim()

    val model: String
        get() = Build.MODEL.orEmpty().trim().ifBlank { "Android-Gateway" }

    val deviceCodename: String
        get() = Build.DEVICE.orEmpty().trim()

    val socModel: String
        get() = runCatching {
            val raw = Build.SOC_MODEL.orEmpty().trim()
            if (raw.isNotBlank() && !raw.equals(Build.UNKNOWN, ignoreCase = true)) {
                raw
            } else {
                readSystemProperty("ro.soc.model")
                    .ifBlank { readSystemProperty("ro.board.platform") }
                    .ifBlank { Build.HARDWARE.orEmpty().trim() }
            }
        }.getOrDefault("")

    val romFamily: String
        get() {
            val oplusVer = readSystemProperty("ro.build.version.oplusrom")
            if (oplusVer.isNotBlank()) {
                val oxygen = readSystemProperty("ro.oxygen.version")
                return if (oxygen.isNotBlank()) "OxygenOS $oxygen" else "ColorOS $oplusVer"
            }
            val hyperOs = readSystemProperty("ro.mi.os.version.name")
            if (hyperOs.isNotBlank()) return "Xiaomi HyperOS $hyperOs"
            val miui = readSystemProperty("ro.miui.ui.version.name")
            if (miui.isNotBlank()) return "Xiaomi MIUI $miui"
            val oneUi = readSystemProperty("ro.build.version.oneui")
            if (oneUi.isNotBlank()) return "Samsung OneUI $oneUi"
            val originOs = readSystemProperty("ro.vivo.os.build.display.id")
                .ifBlank { readSystemProperty("ro.vivo.os.version") }
            if (originOs.isNotBlank()) return "vivo $originOs"
            val magicOs = readSystemProperty("ro.build.version.magic")
            if (magicOs.isNotBlank()) return "Honor MagicOS $magicOs"
            val lineage = readSystemProperty("ro.lineage.version")
            if (lineage.isNotBlank()) return "LineageOS $lineage"
            if (brand.equals("google", ignoreCase = true)) return "Pixel UI"
            return "AOSP"
        }

    /**
     * Compact label for notifications, alerts, and iOS monitor header, e.g. "OnePlus PHB110" or "Pixel 8 Pro".
     */
    fun displayModelLabel(): String {
        val b = brand.replaceFirstChar { if (it.isLowerCase()) it.titlecase() else it.toString() }
        val m = model
        return when {
            b.isBlank() -> m
            m.startsWith(b, ignoreCase = true) -> m
            else -> "$b $m"
        }
    }

    /**
     * Detailed OS + ROM + SoC string synced to iOS via `SimStatusSync.os_version`.
     */
    fun displayOsAndSocSummary(): String {
        val parts = mutableListOf("Android ${Build.VERSION.RELEASE}")
        val rom = romFamily
        if (rom.isNotBlank() && rom != "AOSP") {
            parts.add(rom)
        }
        val soc = socModel
        if (soc.isNotBlank()) {
            parts.add(soc)
        }
        return parts.joinToString(" · ")
    }

    /**
     * Sanitized URL-safe default `device_id` for WebSocket signaling, e.g. `oneplus-phb110` or `google-husky`.
     */
    fun defaultDeviceId(): String {
        val raw = "${brand.ifBlank { "android" }}-${model.ifBlank { deviceCodename.ifBlank { "gateway" } }}"
        return raw.lowercase()
            .replace(Regex("[^a-z0-9]+"), "-")
            .trim('-')
            .ifBlank { "android-gateway" }
    }

    fun readSystemProperty(key: String): String {
        return runCatching {
            val sp = Class.forName("android.os.SystemProperties")
            val get = sp.getMethod("get", String::class.java, String::class.java)
            (get.invoke(null, key, "") as? String).orEmpty().trim()
        }.getOrDefault("")
    }
}
