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
import java.util.concurrent.atomic.AtomicInteger

enum class ChargeAction {
    KEEP_CURRENT,
    ENABLE_CHARGING,  // write "1"
    DISABLE_CHARGING  // write "0"
}

data class ChargeDecision(
    val action: ChargeAction,
    val thermalEmergency: Boolean
)

/**
 * Pure hysteresis policy for OnePlus 11 (PHB110) 45%–55% battery preservation & 42°C thermal cutoff.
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
        // Thermal cutoff always overrides everything (>= 42.0°C -> immediate disconnect)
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
            levelPercent <= RESUME_CHARGE_AT_PERCENT && temperatureCelsius <= THERMAL_SAFE_RESUME_CELSIUS ->
                ChargeDecision(ChargeAction.ENABLE_CHARGING, thermalEmergency = false)
            else ->
                ChargeDecision(ChargeAction.KEEP_CURRENT, thermalEmergency = false)
        }
    }
}

/**
 * Persistent hardware guardian for OnePlus 11 (PHB110):
 * 1. Polls battery capacity & temperature every 60s and drives mmi_charging_enable.
 * 2. Monitors cellular radio health and triggers airplane-mode cycle if out-of-service >= 180s.
 */
class HardwareGuardian(
    private val context: Context,
    private val onAlert: (SystemAlert) -> Unit,
    private val onTelemetryUpdated: (BatteryTelemetry) -> Unit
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

    val basebandHealCount = AtomicInteger(0)

    fun start() {
        if (loopJob?.isActive == true) return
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
        val nodePath = resolveOplusChargeNode()?.absolutePath ?: PRIMARY_OPLUS_CHG_NODE
        return BatteryTelemetry.newBuilder()
            .setLevelPercent(level)
            .setTemperatureC(tempC)
            .setIsCharging(isCharging)
            .setChargeBypassActive(chargeBypassActive)
            .setChargeLimitEnabled(config.chargeLimitEnabled)
            .setChgNodePath(nodePath)
            .build()
    }

    /**
     * Updates cellular registration state observed by SimStateMonitor.
     */
    fun notifyRadioServiceHealth(anySimPresent: Boolean, allHealthyOrRegistered: Boolean) {
        if (!anySimPresent || allHealthyOrRegistered) {
            outOfServiceSinceMs = 0L
            return
        }
        if (outOfServiceSinceMs == 0L) {
            outOfServiceSinceMs = System.currentTimeMillis()
        }
    }

    /**
     * Executes airplane-mode radio recovery via privileged shell.
     */
    fun executeBasebandAirplaneCycle(reason: String): Boolean {
        lastBasebandRecoveryMs = System.currentTimeMillis()
        outOfServiceSinceMs = 0L
        val cmd = "cmd connectivity airplane-mode enable && sleep 5 && cmd connectivity airplane-mode disable"
        val ok = execPrivilegedCommand(cmd)
        if (ok) {
            val count = basebandHealCount.incrementAndGet()
            Log.w(TAG, "Executed baseband airplane-mode recovery (#$count), reason=$reason")
            onAlert(
                SystemAlert.newBuilder()
                    .setAlertId(UUID.randomUUID().toString())
                    .setSeverity("warning")
                    .setTitle("一加 11 基带自动自愈已完成")
                    .setBody("原因：$reason。已通过飞行模式重驻网（累计第 $count 次）。")
                    .setTimestampMs(System.currentTimeMillis())
                    .build()
            )
        }
        return ok
    }

    private fun tickBatteryPolicy(): BatteryTelemetry {
        val (level, tempC, isCharging) = readPowerSupplyMetrics()
        val decision = BatteryChargePolicy.evaluate(
            levelPercent = level,
            temperatureCelsius = tempC,
            limitEnabled = config.chargeLimitEnabled,
            currentlyBypassActive = chargeBypassActive
        )

        when (decision.action) {
            ChargeAction.DISABLE_CHARGING -> {
                if (writeOplusChargingEnable(false)) {
                    chargeBypassActive = true
                }
            }
            ChargeAction.ENABLE_CHARGING -> {
                if (writeOplusChargingEnable(true)) {
                    chargeBypassActive = false
                }
            }
            ChargeAction.KEEP_CURRENT -> Unit
        }

        if (decision.thermalEmergency) {
            onAlert(
                SystemAlert.newBuilder()
                    .setAlertId(UUID.randomUUID().toString())
                    .setSeverity("critical")
                    .setTitle("一加 11 电池高温告警 (${"%.1f".format(tempC)}°C)")
                    .setBody("电池温度达到 ${"%.1f".format(tempC)}°C (>=42°C)，已立即写入 mmi_charging_enable=0 停止充电！")
                    .setTimestampMs(System.currentTimeMillis())
                    .build()
            )
        }

        val telemetry = BatteryTelemetry.newBuilder()
            .setLevelPercent(level)
            .setTemperatureC(tempC)
            .setIsCharging(isCharging && !chargeBypassActive)
            .setChargeBypassActive(chargeBypassActive)
            .setChargeLimitEnabled(config.chargeLimitEnabled)
            .setChgNodePath(resolveOplusChargeNode()?.absolutePath ?: PRIMARY_OPLUS_CHG_NODE)
            .build()
        onTelemetryUpdated(telemetry)
        return telemetry
    }

    private fun tickBasebandWatchdog() {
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

    private fun readSysfsInt(path: String): Int? {
        return runCatching {
            val f = File(path)
            if (f.canRead()) f.readText().trim().toIntOrNull() else null
        }.getOrNull()
    }

    private fun resolveOplusChargeNode(): File? {
        return listOf(PRIMARY_OPLUS_CHG_NODE, FALLBACK_OPLUS_CHG_NODE)
            .map { File(it) }
            .firstOrNull { it.exists() }
    }

    private fun writeOplusChargingEnable(enable: Boolean): Boolean {
        val value = if (enable) "1" else "0"
        val node = resolveOplusChargeNode()
        if (node != null && node.canWrite()) {
            val directOk = runCatching {
                node.writeText(value)
                true
            }.getOrDefault(false)
            if (directOk) return true
        }
        val targetPath = node?.absolutePath ?: PRIMARY_OPLUS_CHG_NODE
        return execPrivilegedCommand("echo $value > $targetPath")
    }

    private fun execPrivilegedCommand(shellCmd: String): Boolean {
        return runCatching {
            val proc = ProcessBuilder("su", "-c", shellCmd)
                .redirectErrorStream(true)
                .start()
            val code = proc.waitFor()
            code == 0
        }.getOrElse { err ->
            Log.w(TAG, "Privileged shell command failed ($shellCmd): ${err.message}")
            false
        }
    }

    companion object {
        private const val TAG = "HardwareGuardian"
        const val PRIMARY_OPLUS_CHG_NODE = "/sys/class/oplus_chg/battery/mmi_charging_enable"
        const val FALLBACK_OPLUS_CHG_NODE = "/sys/devices/virtual/oplus_chg/battery/mmi_charging_enable"
        const val POLL_INTERVAL_MS = 60_000L
        const val OUT_OF_SERVICE_THRESHOLD_MS = 180_000L
        const val RECOVERY_COOLDOWN_MS = 600_000L
    }
}
