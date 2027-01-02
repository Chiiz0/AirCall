package com.cellbridge.agent.sms

import android.content.Context
import android.content.pm.ApplicationInfo
import android.provider.Telephony
import android.util.Log
import com.cellbridge.agent.config.GatewaySystemCommand
import com.cellbridge.agent.config.MESSAGES
import com.cellbridge.agent.config.QuietGatewaySettings
import com.cellbridge.agent.proto.v1.SmsInbound
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.RejectedExecutionException

internal data class InboxRow(val id: Long, val thread: Long, val date: Long) {
    init { require(id > 0 && thread > 0 && date > 0) }
}

internal data class MessagesThread(val id: Int, val last: Int, val unread: Int, val date: Long) {
    companion object {
        private val line = Regex("""Row: 0 _id=(\d+), message_id=(\d+), custom_unread_count=(\d+), sort_timestamp=(\d+)""")
        fun parse(value: String): MessagesThread? {
            val (id, last, count, date) = line.matchEntire(value)?.destructured ?: return null
            return MessagesThread(id.toIntOrNull() ?: return null, last.toIntOrNull() ?: return null,
                count.toIntOrNull() ?: return null, date.toLongOrNull() ?: return null)
                .takeIf { it.id > 0 && it.last > 0 && it.date > 0 }
        }
    }
}

// ColorOS marks a conversation at a time. Require both stores to agree and every
// unread SMS in the thread to have its own accepted relay receipt.
internal fun canMarkConversation(accepted: Set<InboxRow>, unread: Set<InboxRow>, app: MessagesThread): Boolean =
    unread.isNotEmpty() && unread.size == app.unread && accepted.containsAll(unread) &&
        unread.all { it.thread == unread.first().thread } && unread.maxOf { it.date } == app.date

internal fun sameSmsSender(left: String, right: String): Boolean {
    fun normalized(raw: String): String {
        val compact = raw.trim().filterNot { it == ' ' || it == '-' }
        return if (compact.startsWith("+86") && compact.drop(3).all(Char::isDigit)) compact.drop(3) else compact
    }
    return left.isNotBlank() && normalized(left) == normalized(right)
}

/** PHB110 Messages maintains its own inbox, distinct from Android Telephony.
 * Never feed its read status back to the relay, remove a message, or edit the launcher.
 * Pending local receipts contain only numeric row metadata, never SMS content.
 */
internal class GatewaySmsReads(private val context: Context, private val quiet: QuietGatewaySettings) {
    private val worker = Executors.newSingleThreadScheduledExecutor()
    private val pending = mutableSetOf<InboxRow>()
    private val checking = mutableSetOf<Long>()
    private val saved = context.createDeviceProtectedStorageContext()
        .getSharedPreferences("gateway_sms_receipts", Context.MODE_PRIVATE)
    private val resolver get() = context.contentResolver
    @Volatile private var closed = false

    fun close() {
        closed = true
        worker.shutdownNow()
    }

    private fun supported(): Boolean {
        if (closed || !quiet.enabled || !quiet.hasCallVibration) return false
        val info = context.packageManager.getPackageInfo(MESSAGES, 0)
        return info.longVersionCode == GatewaySystemCommand.MESSAGES_VERSION &&
            info.applicationInfo?.let { it.uid in 10000..19999 && it.flags and ApplicationInfo.FLAG_SYSTEM != 0 } == true
    }

    private fun schedule(delay: Long, work: () -> Unit) {
        if (closed) return
        try {
            worker.schedule({
                if (!closed) runCatching { work() }.onFailure {
                    Log.w("AirCallSms", "Local SMS check unavailable: ${it.javaClass.simpleName}")
                }
            }, delay, TimeUnit.MILLISECONDS)
        } catch (_: RejectedExecutionException) { /* service stopped */ }
    }

    private fun save() {
        saved.edit().putStringSet("rows", pending.mapTo(mutableSetOf()) {
            "${it.id}:${it.thread}:${it.date}"
        }).commit()
    }

    // A restart can occur between the relay receipt and Messages completing
    // its asynchronous operation. Restore only previously matched row keys.
    fun resume() = schedule(0) {
        pending.clear()
        if (!supported()) return@schedule
        val cutoff = System.currentTimeMillis() - retention
        saved.getStringSet("rows", emptySet()).orEmpty().take(200).forEach { encoded ->
            runCatching {
                val (id, thread, date) = encoded.split(':').map(String::toLong)
                if (date >= cutoff) pending.add(InboxRow(id, thread, date))
            }
        }
        save()
        pending.forEach { checkThread(it.thread) }
    }

    // Broadcasts can precede the provider insert. Reconnects can acknowledge
    // several rows out of order. Retry after an event, never poll at idle.
    fun accepted(sms: SmsInbound, arrival: Long) {
        if (closed || arrival <= 0 || sms.isFlashSms || sms.subId < 0 || sms.body.isBlank() ||
            sms.sender == "WAP-PUSH" || sms.sender == "Unknown") return
        fun match(attempt: Int) {
            schedule(delays[attempt]) {
                if (!supported()) return@schedule
                val row = runCatching { find(sms, arrival) }.getOrNull()
                if (row == null) {
                    if (attempt < delays.lastIndex) match(attempt + 1)
                    else Log.w("AirCallSms", "No unique system inbox match")
                    return@schedule
                }
                pending.removeAll { it.date < System.currentTimeMillis() - retention }
                pending.add(row)
                while (pending.size > 200) pending.remove(pending.minBy { it.date })
                save()
                checkThread(row.thread)
            }
        }
        match(0)
    }

    private fun checkThread(thread: Long) {
        if (!checking.add(thread)) return
        fun verify(attempt: Int) {
            schedule(delays[attempt]) {
                val done = runCatching { supported() && reconcile(thread, attempt < delays.lastIndex) }
                    .getOrDefault(false)
                if (done || attempt == delays.lastIndex || !quiet.enabled) {
                    checking.remove(thread)
                    if (done) {
                        pending.removeAll { it.thread == thread }
                        save()
                    }
                    Log.i("AirCallSms", "Local SMS read verified=$done")
                } else verify(attempt + 1)
            }
        }
        verify(0)
    }

    private fun find(sms: SmsInbound, arrival: Long): InboxRow? {
        val window = SmsDeduplicator.WINDOW_MS
        // Compare inside our process. Do not pass an address or content to a shell or logs.
        return resolver.query(Telephony.Sms.Inbox.CONTENT_URI,
            arrayOf("_id", "thread_id", "date", "address", "body"),
            "sub_id=? AND date BETWEEN ? AND ?", arrayOf(sms.subId.toString(),
                (arrival - window).toString(), (arrival + window).toString()), null)?.use { c ->
            var row: InboxRow? = null
            while (c.moveToNext()) {
                if (!sameSmsSender(c.getString(3).orEmpty(), sms.sender) || c.getString(4) != sms.body) continue
                if (row != null) return null
                row = InboxRow(c.getLong(0), c.getLong(1), c.getLong(2))
            }
            row
        }
    }

    private fun unread(thread: Long): Set<InboxRow>? =
        resolver.query(Telephony.Sms.Inbox.CONTENT_URI, arrayOf("_id", "date"),
            "thread_id=? AND read=0", arrayOf(thread.toString()), null)?.use { c ->
            buildSet { while (c.moveToNext()) add(InboxRow(c.getLong(0), thread, c.getLong(1))) }
        }

    private fun reconcile(thread: Long, allowWrite: Boolean): Boolean {
        val app = GatewaySystemCommand.conversation(thread) ?: return false
        val rows = unread(thread) ?: return false
        if (app.unread == 0 && rows.isEmpty()) return true
        if (allowWrite && canMarkConversation(pending, rows, app) && supported()) {
            GatewaySystemCommand.markConversation(thread, app, rows)
        }
        // Delivery of the explicit action only queues the native operation. Its
        // result is verified on the next attempt, after both databases have updated.
        return false
    }

    private companion object {
        const val retention = 7 * 86_400_000L
        val delays = longArrayOf(250, 700, 1_500, 3_000, 7_000)
    }
}
