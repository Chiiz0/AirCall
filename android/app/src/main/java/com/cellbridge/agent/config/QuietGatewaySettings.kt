package com.cellbridge.agent.config

import android.content.Context
import android.provider.Settings
import com.cellbridge.agent.hardware.DeviceProfile

internal data class QuietBackup(val original: Int, val released: Boolean = false)
internal enum class QuietAction { ENABLE, RESUME, SUSPEND, DISABLE }

/**
 * A setting is owned only while it still has the value we last wrote. Retire ownership on
 * external changes, including changes made between a normal shutdown and the next launch.
 * A killed process may leave the quiet value applied. Keep the durable backup in that case.
 */
internal fun transitionCallVibration(
    action: QuietAction,
    backup: QuietBackup?,
    read: () -> Int?,
    remember: (QuietBackup?) -> Boolean,
    write: (Int) -> Unit
): Boolean {
    if (action != QuietAction.ENABLE && backup == null) return true
    val live = read()?.takeIf { it in 0..1 } ?: return false
    if (backup != null) {
        if (backup.original != 1) return false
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
    private val smsReceipts = context.createDeviceProtectedStorageContext()
        .getSharedPreferences("gateway_sms_receipts", Context.MODE_PRIVATE)
    private val saved = context.createDeviceProtectedStorageContext()
        .getSharedPreferences("quiet_gateway", Context.MODE_PRIVATE)

    // Verified against the PHB110 ColorOS 16 Phone setting and its Telecom consumer.
    // Never infer this OEM toggle from the generic ring vibration setting.
    val hasCallVibration = DeviceProfile.model.equals("PHB110", true) &&
        DeviceProfile.romFamily.startsWith("ColorOS V16.")
    val enabled: Boolean get() = saved.getBoolean(ENABLED, false)
    private val inbox = SmsChannelGuard(context.applicationContext)
    val needsRestore: Boolean get() = saved.contains(VIBRATION) || inbox.needsRestore
    val inboxMuted: Boolean? get() = inbox.muted

    // Never hold the vibration lock (also used on the main thread) during root I/O.
    fun syncInbox(): Boolean {
        if (!hasCallVibration && !inbox.needsRestore) return true
        return inbox.sync { enabled && hasCallVibration }
    }

    fun vibration(): Int? = runCatching {
        if (hasCallVibration) Settings.System.getInt(resolver, NOTIFICATION_ON_CONNECTED) else null
    }.getOrNull()?.takeIf { it in 0..1 }

    fun setEnabled(enable: Boolean): Boolean = synchronized(editLock) {
        if (enable && (!hasCallVibration || enabled || needsRestore)) return false
        if (!saved.edit().putBoolean(ENABLED, enable).commit()) return false
        if (!enable) smsReceipts.edit().clear().apply()
        applyVibration(if (enable) QuietAction.ENABLE else QuietAction.DISABLE)
    }

    fun serviceStarted(): Boolean = synchronized(editLock) {
        // Forget the early build's backup without touching Developer options.
        if (saved.contains("STAY_AWAKE")) {
            saved.edit().remove("STAY_AWAKE").remove("STAY_AWAKE_released").apply()
        }
        if (enabled) applyVibration(QuietAction.RESUME) else !needsRestore || applyVibration(QuietAction.DISABLE)
    }

    fun serviceStopping(): Boolean = synchronized(editLock) {
        !enabled || applyVibration(QuietAction.SUSPEND)
    }

    private fun applyVibration(action: QuietAction): Boolean {
        val backup = if (saved.contains(VIBRATION)) {
            QuietBackup(saved.getInt(VIBRATION, 0), saved.getBoolean(RELEASED, false))
        } else null
        return transitionCallVibration(
            action, backup,
            read = ::vibration,
            remember = { value ->
                val edit = saved.edit()
                if (value == null) edit.remove(VIBRATION).remove(RELEASED)
                else edit.putInt(VIBRATION, value.original).putBoolean(RELEASED, value.released)
                edit.commit()
            },
            write = { Settings.System.putInt(resolver, NOTIFICATION_ON_CONNECTED, it) }
        )
    }

    companion object {
        private const val VIBRATION = "CALL_VIBRATION"
        private const val RELEASED = "CALL_VIBRATION_released"
        private const val ENABLED = "enabled"
        private const val NOTIFICATION_ON_CONNECTED = "notification_on_connected"
        private val editLock = Any()
    }
}
