package com.cellbridge.agent.hardware

import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.BatteryManager
import android.util.Log
import com.cellbridge.agent.config.GatewayConfig
import com.cellbridge.agent.proto.v1.BatteryTelemetry
import com.cellbridge.agent.proto.v1.SystemAlert
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import java.io.File
import java.util.UUID
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

enum class ChargeAction {
    KEEP_CURRENT,
    ENABLE_CHARGING,
    DISABLE_CHARGING
}

data class ChargeDecision(
    val action: ChargeAction,
    val thermalEmergency: Boolean
)

/**
 * Describes a kernel sysfs charging switch and its exact polarity (`enableValue` vs `disableValue`).
 * Critical because `mmi_charging_enable` / `charging_enabled` use `1`=charge / `0`=bypass, whereas
 * `input_suspend`, `charge_disable`, and Samsung `batt_slate_mode` use `0`=charge / `1`=bypass!
 */
data class ChargeControlSwitch(
    val vendorProfile: String,
    val sysfsPath: String,
    val enableValue: String,
    val disableValue: String
) {
    fun valueFor(enableCharging: Boolean): String = if (enableCharging) enableValue else disableValue
    fun isBypassActiveForRawValue(raw: String): Boolean = raw.trim() == disableValue
}

/**
 * Multi-OEM kernel charging control catalog covering OPPO/OnePlus/Realme, Xiaomi/Redmi/POCO,
 * Google Pixel, Samsung Galaxy, vivo/iQOO, Huawei/Honor, ASUS/Motorola/Sony/Nothing, and generic QCOM/MTK kernels.
 */
object ChargeControlCatalog {

    val KNOWN_SWITCHES: List<ChargeControlSwitch> = listOf(
        // OPPO / OnePlus / Realme (ColorOS, OxygenOS, RealmeUI)
        ChargeControlSwitch("Oplus (ColorOS/OxygenOS)", "/sys/class/oplus_chg/battery/mmi_charging_enable", "1", "0"),
        ChargeControlSwitch("Oplus Virtual", "/sys/devices/virtual/oplus_chg/battery/mmi_charging_enable", "1", "0"),
        ChargeControlSwitch("Oplus PowerSupply", "/sys/class/power_supply/battery/mmi_charging_enable", "1", "0"),

        // Google Pixel (Tensor & Snapdragon Pixel kernels)
        ChargeControlSwitch("Google Pixel Charger", "/sys/devices/platform/soc/soc:google,charger/charge_disable", "0", "1"),
        ChargeControlSwitch("Google Pixel PowerSupply", "/sys/class/power_supply/battery/charge_disable", "0", "1"),

        // Xiaomi / Redmi / POCO (HyperOS & MIUI — Qualcomm PMIC & MediaTek charger)
        ChargeControlSwitch("Qualcomm QCOM-Battery (Xiaomi/AOSP)", "/sys/class/qcom-battery/input_suspend", "0", "1"),
        ChargeControlSwitch("MediaTek / Transsion / Redmi", "/sys/devices/platform/charger/tran_aichg_disable_charger", "0", "1"),
        ChargeControlSwitch("Xiaomi NightCharging", "/sys/class/power_supply/battery/night_charging", "0", "1"),

        // Samsung Galaxy (OneUI — Snapdragon & Exynos)
        ChargeControlSwitch("Samsung Slate Mode", "/sys/class/power_supply/battery/batt_slate_mode", "0", "1"),
        ChargeControlSwitch("Samsung Store Mode", "/sys/class/power_supply/battery/store_mode", "0", "1"),

        // vivo / iQOO (OriginOS / FuntouchOS)
        ChargeControlSwitch("vivo CMS Charger", "/sys/class/power_supply/cms/charging_enabled", "1", "0"),

        // Huawei / Honor
        ChargeControlSwitch("Huawei/Honor Charger", "/sys/class/hw_power/charger/charge_data/enable_charger", "1", "0"),

        // Generic Qualcomm / MediaTek / Sony / ASUS / Motorola / Nothing / LineageOS kernels
        ChargeControlSwitch("Generic Battery InputSuspend", "/sys/class/power_supply/battery/input_suspend", "0", "1"),
        ChargeControlSwitch("Generic Battery ChargingEnabled", "/sys/class/power_supply/battery/charging_enabled", "1", "0"),
        ChargeControlSwitch("Generic BatteryChgEnabled", "/sys/class/power_supply/battery/battery_charging_enabled", "1", "0"),
        ChargeControlSwitch("MediaTek Platform Charger", "/sys/devices/platform/charger/charging_enabled", "1", "0")
    )

    private val SAFE_SYSFS_PATH_REGEX = Regex("""^/sys/[A-Za-z0-9_.,/:-]+$""")
    private val SAFE_SWITCH_VALUE_REGEX = Regex("""^[A-Za-z0-9_-]{1,16}$""")

    /**
     * Parses an optional user override spec `/sys/path/to/node[:enableVal:disableVal]`.
     * Parses trailing `:enableVal:disableVal` from the right so device-tree directory names containing colons
     * (e.g. `/sys/devices/platform/soc/soc:google,charger/charge_disable:0:1`) are preserved intact,
     * while enforcing strict character whitelists against path traversal or shell metacharacters.
     */
    fun parseCustomSpec(spec: String): ChargeControlSwitch? {
        val trimmed = spec.trim()
        if (trimmed.isEmpty() || !trimmed.startsWith("/sys/") || trimmed.contains("..")) return null

        var path = trimmed
        var explicitEnable: String? = null
        var explicitDisable: String? = null

        val lastColon = trimmed.lastIndexOf(':')
        if (lastColon > 5) {
            val prevColon = trimmed.lastIndexOf(':', lastColon - 1)
            // Only treat trailing `:enable:disable` as polarity values if neither token contains '/'
            if (prevColon > 5 && !trimmed.substring(prevColon + 1).contains('/')) {
                val candPath = trimmed.substring(0, prevColon).trim()
                val candEnable = trimmed.substring(prevColon + 1, lastColon).trim()
                val candDisable = trimmed.substring(lastColon + 1).trim()
                if (SAFE_SWITCH_VALUE_REGEX.matches(candEnable) && SAFE_SWITCH_VALUE_REGEX.matches(candDisable)) {
                    path = candPath
                    explicitEnable = candEnable
                    explicitDisable = candDisable
                } else {
                    return null
                }
            }
        }

        if (!SAFE_SYSFS_PATH_REGEX.matches(path)) return null

        return if (explicitEnable != null && explicitDisable != null) {
            ChargeControlSwitch("Custom Override", path, explicitEnable, explicitDisable)
        } else {
            val inverted = path.endsWith("suspend") || path.endsWith("disable") || path.endsWith("slate_mode") || path.endsWith("store_mode")
            if (inverted) {
                ChargeControlSwitch("Custom Override", path, "0", "1")
            } else {
                ChargeControlSwitch("Custom Override", path, "1", "0")
            }
        }
    }

    /**
     * Resolves the active charging control switch by checking any custom user spec first,
     * followed by probing [KNOWN_SWITCHES] via [pathExists].
     */
    fun resolveSwitch(
        customSpec: String = "",
        pathExists: (String) -> Boolean = { File(it).exists() }
    ): ChargeControlSwitch? {
        parseCustomSpec(customSpec)?.let { custom ->
            if (pathExists(custom.sysfsPath)) return custom
        }
        return KNOWN_SWITCHES.firstOrNull { pathExists(it.sysfsPath) }
    }
}

/**
 * Pure hysteresis policy for 24/7 plugged-in Android gateways: 45%–55% battery preservation & 42°C thermal cutoff.
 */
object BatteryChargePolicy {
    const val STOP_CHARGE_AT_PERCENT = 55
    const val RESUME_CHARGE_AT_PERCENT = 45
    const val THERMAL_CUTOFF_CELSIUS = 42.0f
    const val THERMAL_SAFE_RESUME_CELSIUS = 40.0f

    fun evaluate(
        levelPercent: Int,
        temperatureCelsius: Float,
        limitEnabled: Boolean,
        currentlyBypassActive: Boolean
    ): ChargeDecision {
        // Thermal cutoff always overrides everything (>= 42.0°C -> immediate disconnect + alert)
        if (temperatureCelsius >= THERMAL_CUTOFF_CELSIUS) {
            return ChargeDecision(ChargeAction.DISABLE_CHARGING, thermalEmergency = true)
        }

        if (!limitEnabled) {
            return if (currentlyBypassActive) {
                ChargeDecision(ChargeAction.ENABLE_CHARGING, thermalEmergency = false)
            } else {
                ChargeDecision(ChargeAction.KEEP_CURRENT, thermalEmergency = false)
            }
        }

        return when {
            levelPercent >= STOP_CHARGE_AT_PERCENT ->
                ChargeDecision(ChargeAction.DISABLE_CHARGING, thermalEmergency = false)
            levelPercent <= RESUME_CHARGE_AT_PERCENT && temperatureCelsius < THERMAL_SAFE_RESUME_CELSIUS ->
                ChargeDecision(ChargeAction.ENABLE_CHARGING, thermalEmergency = false)
            else ->
                ChargeDecision(ChargeAction.KEEP_CURRENT, thermalEmergency = false)
        }
    }
}

/**
 * Persistent multi-OEM hardware guardian:
 * 1. Auto-detects OEM battery charging control sysfs switch (Oplus, Xiaomi, Pixel, Samsung, vivo, Honor, MTK/QCOM)
 *    and enforces 45%–55% charge preservation + 42°C thermal emergency cutoff every 60s.
 * 2. Monitors cellular radio & VoLTE/IMS health and triggers root airplane-mode cycle if out-of-service >= 180s.
 */
class HardwareGuardian(
    private val context: Context,
    private val onAlert: (SystemAlert) -> Unit,
    private val onTelemetryUpdated: (BatteryTelemetry) -> Unit,
    private val isCallActiveProvider: () -> Boolean = { false }
) {

    private val config = GatewayConfig(context)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private var loopJob: Job? = null

    @Volatile
    private var chargeBypassActive: Boolean = false

    @Volatile
    private var outOfServiceSinceMs: Long = 0L

    @Volatile
    private var lastBasebandRecoveryMs: Long = 0L

    @Volatile
    private var lastThermalAlertMs: Long = 0L

    val basebandHealCount = AtomicInteger(0)

    fun resolveActiveChargeSwitch(): ChargeControlSwitch? {
        return ChargeControlCatalog.resolveSwitch(config.customChargeNodeSpec) { path ->
            File(path).exists()
        }
    }

    fun start() {
        if (loopJob?.isActive == true) return
        // Read current sysfs charge bypass state on startup so 46%-54% hysteresis deadband stays accurate across restarts
        resolveActiveChargeSwitch()?.let { sw ->
            readSysfsText(sw.sysfsPath)?.let { rawVal ->
                chargeBypassActive = sw.isBypassActiveForRawValue(rawVal)
            }
        }
        loopJob = scope.launch {
            while (isActive) {
                runCatching { tickBatteryPolicy() }
                runCatching { tickBasebandWatchdog() }
                delay(POLL_INTERVAL_MS)
            }
        }
    }

    fun stop() {
        loopJob?.cancel()
        loopJob = null
    }

    fun setChargeLimitEnabled(enabled: Boolean): BatteryTelemetry {
        config.chargeLimitEnabled = enabled
        return tickBatteryPolicy()
    }

    fun readCurrentBatteryTelemetry(): BatteryTelemetry {
        val (level, tempC, isCharging) = readPowerSupplyMetrics()
        val sw = resolveActiveChargeSwitch()
        val nodeDesc = sw?.let { "${it.vendorProfile}: ${it.sysfsPath}" } ?: UNSUPPORTED_CHG_NODE
        return BatteryTelemetry.newBuilder()
            .setLevelPercent(level)
            .setTemperatureC(tempC)
            .setIsCharging(isCharging && !chargeBypassActive)
            .setChargeBypassActive(chargeBypassActive)
            .setChargeLimitEnabled(config.chargeLimitEnabled)
            .setChgNodePath(nodeDesc)
            .build()
    }

    /**
     * Updates cellular registration state observed by SimStateMonitor.
     */
    fun notifyRadioServiceHealth(anySimPresent: Boolean, allHealthyOrRegistered: Boolean) {
        // Critical DSDS hardware law: during an active voice call on SIM1, single-transceiver DSDS phones
        // temporarily suspend SIM2 RF/IMS registration. Never arm the 180s outage timer while in a call!
        if (!anySimPresent || allHealthyOrRegistered || isCallActiveProvider()) {
            outOfServiceSinceMs = 0L
            return
        }
        if (outOfServiceSinceMs == 0L) {
            outOfServiceSinceMs = System.currentTimeMillis()
        }
    }

    /**
     * Executes airplane-mode radio recovery via privileged shell (`cmd connectivity airplane-mode` with `settings` fallback).
     */
    fun executeBasebandAirplaneCycle(reason: String, allowDuringCall: Boolean = false): Boolean {
        if (!allowDuringCall && isCallActiveProvider()) {
            Log.i(TAG, "Skipping baseband airplane-mode cycle while a cellular call is active (reason=$reason)")
            outOfServiceSinceMs = 0L
            return false
        }
        lastBasebandRecoveryMs = System.currentTimeMillis()
        outOfServiceSinceMs = 0L
        val cmd = """
            (cmd connectivity airplane-mode enable || (settings put global airplane_mode_on 1 && am broadcast -a android.intent.action.AIRPLANE_MODE --ez state true)) &&
            sleep 5 &&
            (cmd connectivity airplane-mode disable || (settings put global airplane_mode_on 0 && am broadcast -a android.intent.action.AIRPLANE_MODE --ez state false))
        """.trimIndent()
        val ok = execPrivilegedCommand(cmd)
        if (ok) {
            val count = basebandHealCount.incrementAndGet()
            val devLabel = DeviceProfile.displayModelLabel()
            Log.w(TAG, "Executed baseband airplane-mode recovery (#$count) on $devLabel, reason=$reason")
            onAlert(
                SystemAlert.newBuilder()
                    .setAlertId(UUID.randomUUID().toString())
                    .setSeverity("warning")
                    .setTitle("$devLabel 基带自动自愈已完成")
                    .setBody("原因：$reason。已通过飞行模式重驻网（累计第 $count 次）。")
                    .setTimestampMs(System.currentTimeMillis())
                    .build()
            )
        }
        return ok
    }

    private fun tickBatteryPolicy(): BatteryTelemetry {
        val (level, tempC, isCharging) = readPowerSupplyMetrics()
        val activeSwitch = resolveActiveChargeSwitch()
        val decision = BatteryChargePolicy.evaluate(
            levelPercent = level,
            temperatureCelsius = tempC,
            limitEnabled = config.chargeLimitEnabled,
            currentlyBypassActive = chargeBypassActive
        )

        var cutSucceeded = false
        if (activeSwitch != null) {
            when (decision.action) {
                ChargeAction.DISABLE_CHARGING -> {
                    if (writeChargingSwitch(activeSwitch, enableCharging = false)) {
                        chargeBypassActive = true
                        cutSucceeded = true
                    }
                }
                ChargeAction.ENABLE_CHARGING -> {
                    if (writeChargingSwitch(activeSwitch, enableCharging = true)) {
                        chargeBypassActive = false
                    }
                }
                ChargeAction.KEEP_CURRENT -> Unit
            }
        } else {
            chargeBypassActive = false
        }

        if (decision.thermalEmergency) {
            val nowMs = System.currentTimeMillis()
            if (nowMs - lastThermalAlertMs >= THERMAL_ALERT_COOLDOWN_MS) {
                lastThermalAlertMs = nowMs
                val devLabel = DeviceProfile.displayModelLabel()
                val actionNote = if (activeSwitch != null && (cutSucceeded || chargeBypassActive)) {
                    "已立即写入 ${activeSwitch.sysfsPath}=${activeSwitch.disableValue} 切断充电！"
                } else {
                    "当前内核未暴露充电控制节点，请检查网关散热环境！"
                }
                onAlert(
                    SystemAlert.newBuilder()
                        .setAlertId(UUID.randomUUID().toString())
                        .setSeverity("critical")
                        .setTitle("$devLabel 电池高温告警 (${"%.1f".format(tempC)}°C)")
                        .setBody("电池温度达到 ${"%.1f".format(tempC)}°C (>=42°C)，$actionNote")
                        .setTimestampMs(nowMs)
                        .build()
                )
            }
        }

        val nodeDesc = activeSwitch?.let { "${it.vendorProfile}: ${it.sysfsPath}" } ?: UNSUPPORTED_CHG_NODE
        val telemetry = BatteryTelemetry.newBuilder()
            .setLevelPercent(level)
            .setTemperatureC(tempC)
            .setIsCharging(isCharging && !chargeBypassActive)
            .setChargeBypassActive(chargeBypassActive)
            .setChargeLimitEnabled(config.chargeLimitEnabled)
            .setChgNodePath(nodeDesc)
            .build()
        onTelemetryUpdated(telemetry)
        return telemetry
    }

    private fun tickBasebandWatchdog() {
        if (isCallActiveProvider()) {
            outOfServiceSinceMs = 0L
            return
        }
        val since = outOfServiceSinceMs
        if (since == 0L) return
        val now = System.currentTimeMillis()
        // Enforce 180s continuous outage threshold and 10m minimum cooldown between recoveries
        if (now - since >= OUT_OF_SERVICE_THRESHOLD_MS && now - lastBasebandRecoveryMs >= RECOVERY_COOLDOWN_MS) {
            executeBasebandAirplaneCycle("连续 180 秒无服务或 VoLTE 掉注册")
        }
    }

    private fun readPowerSupplyMetrics(): Triple<Int, Float, Boolean> {
        val capSysfs = readSysfsInt("/sys/class/power_supply/battery/capacity")
        val tempSysfsTenths = readSysfsInt("/sys/class/power_supply/battery/temp")

        val sticky = context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val levelFallback = sticky?.let {
            val l = it.getIntExtra(BatteryManager.EXTRA_LEVEL, 50)
            val s = it.getIntExtra(BatteryManager.EXTRA_SCALE, 100).coerceAtLeast(1)
            (l * 100) / s
        } ?: 50
        val tempFallbackTenths = sticky?.getIntExtra(BatteryManager.EXTRA_TEMPERATURE, 300) ?: 300
        val status = sticky?.getIntExtra(BatteryManager.EXTRA_STATUS, BatteryManager.BATTERY_STATUS_UNKNOWN)
            ?: BatteryManager.BATTERY_STATUS_UNKNOWN

        val level = capSysfs ?: levelFallback
        val tempC = (tempSysfsTenths ?: tempFallbackTenths) / 10.0f
        val isCharging = status == BatteryManager.BATTERY_STATUS_CHARGING ||
            status == BatteryManager.BATTERY_STATUS_FULL
        return Triple(level, tempC, isCharging)
    }

    private fun readSysfsText(path: String): String? {
        val direct = runCatching {
            val f = File(path)
            if (f.canRead()) f.readText().trim() else null
        }.getOrNull()
        if (!direct.isNullOrEmpty()) return direct

        return runCatching {
            val quotedPath = shellQuote(path)
            val proc = ProcessBuilder("su", "-c", "cat $quotedPath 2>/dev/null").start()
            if (proc.waitFor(5, TimeUnit.SECONDS) && proc.exitValue() == 0) {
                proc.inputStream.bufferedReader().readText().trim().takeIf { it.isNotEmpty() }
            } else {
                null
            }
        }.getOrNull()
    }

    private fun readSysfsInt(path: String): Int? {
        return runCatching {
            val f = File(path)
            if (f.canRead()) f.readText().trim().toIntOrNull() else null
        }.getOrNull()
    }

    private fun writeChargingSwitch(sw: ChargeControlSwitch, enableCharging: Boolean): Boolean {
        val value = sw.valueFor(enableCharging)
        val node = File(sw.sysfsPath)
        if (node.exists() && node.canWrite()) {
            val directOk = runCatching {
                node.writeText(value)
                true
            }.getOrDefault(false)
            if (directOk) return true
        }
        val quotedPath = shellQuote(sw.sysfsPath)
        val quotedVal = shellQuote(value)
        return execPrivilegedCommand("chmod 0666 $quotedPath 2>/dev/null; printf '%s' $quotedVal > $quotedPath")
    }

    private fun execPrivilegedCommand(shellCmd: String): Boolean {
        return runCatching {
            val proc = ProcessBuilder("su", "-c", shellCmd)
                .redirectErrorStream(true)
                .start()
            val finished = proc.waitFor(15, TimeUnit.SECONDS)
            if (!finished) {
                proc.destroyForcibly()
                Log.w(TAG, "Privileged shell command timed out after 15s: $shellCmd")
                return@runCatching false
            }
            proc.exitValue() == 0
        }.getOrElse { err ->
            Log.w(TAG, "Privileged shell command failed ($shellCmd): ${err.message}")
            false
        }
    }

    companion object {
        private const val TAG = "HardwareGuardian"
        const val PRIMARY_OPLUS_CHG_NODE = "/sys/class/oplus_chg/battery/mmi_charging_enable"
        const val FALLBACK_OPLUS_CHG_NODE = "/sys/devices/virtual/oplus_chg/battery/mmi_charging_enable"
        const val UNSUPPORTED_CHG_NODE = "UNSUPPORTED"
        const val POLL_INTERVAL_MS = 60_000L
        const val OUT_OF_SERVICE_THRESHOLD_MS = 180_000L
        const val RECOVERY_COOLDOWN_MS = 600_000L
        const val THERMAL_ALERT_COOLDOWN_MS = 600_000L

        internal fun shellQuote(raw: String): String = "'" + raw.replace("'", "'\"'\"'") + "'"
    }
}
