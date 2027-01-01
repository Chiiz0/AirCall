package com.cellbridge.agent.config

import android.content.Context
import android.provider.Settings
import com.cellbridge.agent.hardware.DeviceProfile

internal enum class QuietSetting {
    STAY_AWAKE, CALL_VIBRATION;

    fun accepts(value: Int): Boolean = when (this) {
        STAY_AWAKE -> value in 0..15 // AC, USB, wireless and dock bit mask
        CALL_VIBRATION -> value in 0..1
    }
}

internal data class QuietBackup(val original: Int, val released: Boolean = false)
internal enum class QuietAction { ENABLE, RESUME, SUSPEND, DISABLE }

/**
 * A setting is owned only while it still has the value we last wrote. Retire ownership on
 * external changes, including changes made between a normal shutdown and the next launch.
 * A killed process may leave the quiet value applied. Keep the durable backup in that case.
 */
internal fun QuietSetting.transition(
    action: QuietAction,
    backup: QuietBackup?,
    read: () -> Int?,
    remember: (QuietBackup?) -> Boolean,
    write: (Int) -> Unit
): Boolean {
    if (action != QuietAction.ENABLE && backup == null) return true
    val live = read()?.takeIf(::accepts) ?: return false
    if (backup != null) {
        if (backup.original <= 0 || !accepts(backup.original)) return false
        val expected = if (backup.released) backup.original else 0
        if (live != expected) return remember(null)
    }
    val applying = action == QuietAction.ENABLE || action == QuietAction.RESUME
    if (applying && live == 0) return true
    if (!applying && backup?.released == true) {
        return action == QuietAction.SUSPEND || remember(null)
    }
    val original = backup?.original ?: live
    val target = if (applying) 0 else original
    if (read() != live) return false
    // Persist before the system write, even if Android terminates us during the Binder call.
    if (applying && !remember(QuietBackup(original))) return false
    runCatching { write(target) }
    val actual = read()
    if (actual != target) {
        if (applying && actual == live) remember(backup)
        return false
    }
    if (applying) return true
    return remember(if (action == QuietAction.SUSPEND) QuietBackup(original, released = true) else null)
}

/** Whole-device preferences. No work on the call path and no polling or notification hooks. */
internal class QuietGatewaySettings(context: Context) {
    private val resolver = context.contentResolver
    private val saved = context.createDeviceProtectedStorageContext()
        .getSharedPreferences("quiet_gateway", Context.MODE_PRIVATE)

    // Verified against the PHB110 ColorOS 16 Phone setting and its Telecom consumer.
    // Never infer this OEM toggle from the generic ring vibration setting.
    val hasCallVibration = DeviceProfile.model.equals("PHB110", true) &&
        DeviceProfile.romFamily.startsWith("ColorOS V16.")
    val enabled: Boolean get() = saved.getBoolean(ENABLED, false)
    val needsRestore: Boolean get() = QuietSetting.values().any { saved.contains(it.name) }

    fun read(setting: QuietSetting): Int? = runCatching {
        when (setting) {
            QuietSetting.STAY_AWAKE -> Settings.Global.getInt(resolver, Settings.Global.STAY_ON_WHILE_PLUGGED_IN)
            QuietSetting.CALL_VIBRATION -> if (hasCallVibration) {
                Settings.System.getInt(resolver, NOTIFICATION_ON_CONNECTED)
            } else null
        }
    }.getOrNull()?.takeIf(setting::accepts)

    fun setEnabled(enable: Boolean): Boolean = synchronized(editLock) {
        if (enable && (enabled || needsRestore)) return false
        if (!saved.edit().putBoolean(ENABLED, enable).commit()) return false
        applyAll(if (enable) QuietAction.ENABLE else QuietAction.DISABLE)
    }

    fun serviceStarted(): Boolean = synchronized(editLock) {
        if (enabled) applyAll(QuietAction.RESUME) else !needsRestore || applyAll(QuietAction.DISABLE)
    }

    fun serviceStopping(): Boolean = synchronized(editLock) {
        !enabled || applyAll(QuietAction.SUSPEND)
    }

    private fun applyAll(action: QuietAction): Boolean {
        var successful = true
        for (setting in QuietSetting.values()) {
            if (setting == QuietSetting.CALL_VIBRATION && !hasCallVibration && !saved.contains(setting.name)) continue
            val released = setting.name + "_released"
            val backup = if (saved.contains(setting.name)) {
                QuietBackup(saved.getInt(setting.name, 0), saved.getBoolean(released, false))
            } else null
            val changed = setting.transition(
                action, backup,
                read = { read(setting) },
                remember = { value ->
                    val edit = saved.edit()
                    if (value == null) edit.remove(setting.name).remove(released)
                    else edit.putInt(setting.name, value.original).putBoolean(released, value.released)
                    edit.commit()
                },
                write = { value ->
                    when (setting) {
                        QuietSetting.STAY_AWAKE ->
                            Settings.Global.putInt(resolver, Settings.Global.STAY_ON_WHILE_PLUGGED_IN, value)
                        QuietSetting.CALL_VIBRATION ->
                            Settings.System.putInt(resolver, NOTIFICATION_ON_CONNECTED, value)
                    }
                }
            )
            if (!changed) successful = false
        }
        return successful
    }

    companion object {
        private const val ENABLED = "enabled"
        private const val NOTIFICATION_ON_CONNECTED = "notification_on_connected"
        private val editLock = Any()
    }
}
