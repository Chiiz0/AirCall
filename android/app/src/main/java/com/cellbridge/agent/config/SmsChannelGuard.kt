package com.cellbridge.agent.config

import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.content.pm.ApplicationInfo
import android.os.Process
import android.util.Log
import androidx.annotation.Keep

internal const val MESSAGES = "com.android.mms"
private const val INBOX = "message_notification_channel_id_1"
private const val BACKUP = "sms_inbox_channel"
private const val APPLIED = "sms_inbox_applied"
private const val OVERRIDE = "sms_inbox_overridden"

internal data class InboxChannel(val uid: Int, val importance: Int, val userSet: Boolean) {
    init {
        require(uid in 10000..19999 && importance in 0..5)
    }

    fun encode() = "$uid,$importance,$userSet"

    companion object {
        fun parse(raw: String): InboxChannel {
            val fields = raw.split(',')
            require(fields.size == 3)
            return InboxChannel(fields[0].toInt(), fields[1].toInt(), fields[2].toBooleanStrict())
        }
    }
}

/** Keep an original only for a channel we actually change. Persist it before
 * Binder writes, including across a killed process or an unavailable root grant. */
internal fun reconcileInbox(
    enabled: Boolean,
    backup: InboxChannel?,
    current: InboxChannel,
    applied: Boolean,
    save: (InboxChannel?, Boolean) -> Boolean,
    change: (InboxChannel) -> InboxChannel?
): Boolean {
    if (backup != null && (backup.uid != current.uid || backup.importance == 0)) return false
    if (enabled) {
        if (current.importance == 0) return true
        if (backup != null && (applied || backup != current)) {
            // After a verified block, even re-enabling at the old level is a manual override.
            save(null, true)
            return false
        }
        if (backup == null && !save(current, false)) return false
        val muted = current.copy(importance = 0, userSet = true)
        return change(muted) == muted
    }
    if (backup == null) return true
    // Restore only our own block. Never overwrite a subsequent user choice.
    if (current.importance == 0 && change(backup) != backup) return false
    return save(null, false)
}

/** PHB110's ordinary SMS channel only. Never read notifications, change the
 * default SMS role, revoke the package's permissions or update the SMS provider. */
internal class SmsChannelGuard(private val context: Context) {
    private val saved = context.createDeviceProtectedStorageContext()
        .getSharedPreferences("quiet_gateway", Context.MODE_PRIVATE)

    val needsRestore get() = saved.contains(BACKUP) || saved.contains(OVERRIDE)
    val muted: Boolean? get() = verified

    fun sync(enabled: () -> Boolean): Boolean = synchronized(lock) {
        val active = enabled()
        val ok = runCatching {
            if (!active && !saved.contains(BACKUP)) return@runCatching !needsRestore || save(null, false)
            if (active && saved.contains(OVERRIDE)) return@runCatching false
            val backup = saved.getString(BACKUP, null)?.let(InboxChannel::parse)
            val info = context.packageManager.getApplicationInfo(MESSAGES, 0)
            require(info.flags and ApplicationInfo.FLAG_SYSTEM != 0 && info.uid in 10000..19999)
            val current = GatewaySystemCommand.inbox(context, info.uid, active) ?: return@runCatching false
            val verifiedChange = reconcileInbox(active, backup, current, saved.getBoolean(APPLIED, false), ::save) { target ->
                GatewaySystemCommand.inbox(context, info.uid, active, current, target)
            }
            if (active && verifiedChange && saved.contains(BACKUP) && !saved.contains(APPLIED)) {
                saved.edit().putBoolean(APPLIED, true).commit()
            } else verifiedChange
        }.onFailure { Log.w("AirCallSms", "Channel unavailable: ${it.javaClass.simpleName}") }.getOrDefault(false)
        verified = if (active) ok else null
        if (active || !ok) Log.i("AirCallSms", "Inbox channel quiet=$active verified=$ok")
        ok
    }

    private fun save(value: InboxChannel?, overridden: Boolean): Boolean {
        val edit = saved.edit().putString(BACKUP, value?.encode()).remove(APPLIED)
        if (overridden) edit.putBoolean(OVERRIDE, true) else edit.remove(OVERRIDE)
        return edit.commit()
    }

    companion object {
        private val lock = Any()
        @Volatile private var verified: Boolean? = null
    }
}

/** Short-lived app_process entry point. No exported component or resident listener.
 * The system revalidates the package/uid pair. Only the inbox importance is edited. */
@Keep
internal object SmsChannelCommand {
    @JvmStatic fun main(args: Array<String>) {
        require(Process.myUid() == 0)
        val uid = args[0].toInt()
        require(uid in 10000..19999)
        val api = Class.forName("android.app.INotificationManager")
        val service = NotificationManager::class.java.getDeclaredMethod("getService").invoke(null)
        val get = api.getMethod("getNotificationChannelForPackage", String::class.java, Int::class.java,
            String::class.java, String::class.java, Boolean::class.java)
        val critical = NotificationChannel::class.java.getMethod("isImportanceLockedByCriticalDeviceFunction")
        fun read(): NotificationChannel {
            val ch = get.invoke(service, MESSAGES, uid, INBOX, null, false) as NotificationChannel
            require(ch.id == INBOX && ch.conversationId == null && critical.invoke(ch) == false)
            return ch
        }
        fun state(ch: NotificationChannel) = InboxChannel(uid, ch.importance, ch.hasUserSetImportance())
        val channel = read()
        if (args.size == 3) {
            val before = InboxChannel.parse(args[1])
            val target = InboxChannel.parse(args[2])
            require(before == state(channel) && target.uid == uid)
            require((before.importance == 0) != (target.importance == 0))
            val unlock = api.getMethod("unlockNotificationChannel", String::class.java, Int::class.java, String::class.java)
            channel.importance = target.importance
            api.getMethod("updateNotificationChannelForPackage", String::class.java, Int::class.java,
                NotificationChannel::class.java).invoke(service, MESSAGES, uid, channel)
            if (!target.userSet && state(read()) == target.copy(userSet = true)) {
                unlock.invoke(service, MESSAGES, uid, INBOX)
            }
        } else require(args.size == 2 && args[1] == "read")
        println("inbox=" + state(read()).encode())
        System.out.flush()
    }
}
