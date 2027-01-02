package com.cellbridge.agent.config

import android.content.Context
import android.os.SystemClock
import android.util.Log
import com.cellbridge.agent.audio.OplusVoiceRx
import com.cellbridge.agent.sms.InboxRow
import com.cellbridge.agent.sms.MessagesThread

/** Start only the two fixed, one-shot entry points in this installed APK. They
 * finish their Binder writes and readback before flushing a single result line.
 * app_process itself can take another second to exit on ColorOS. */
internal object GatewaySystemCommand {
    fun voiceRx(context: Context, mute: Boolean): Boolean {
        val deadline = SystemClock.elapsedRealtime() + 1_500
        return run(context, OplusVoiceRx::class.java, "$mute $deadline", 1_900) == "rx=$mute"
    }

    fun inbox(context: Context, uid: Int, requireDefault: Boolean,
              before: InboxChannel? = null, target: InboxChannel? = null): InboxChannel? {
        val args = if (before != null && target != null) "$uid ${before.encode()} ${target.encode()}" else "$uid read"
        val role = if (requireDefault)
            """[ "$(cmd role get-role-holders --user 0 android.app.role.SMS)" = "$MESSAGES" ] || exit 3; """
        else ""
        return run(context, SmsChannelCommand::class.java, args, 4_000, role)
            ?.takeIf { it.startsWith("inbox=") }?.substringAfter('=')?.let(InboxChannel::parse)?.takeIf { it.uid == uid }
    }

    // This version's explicit notification action 0 is "mark as read". Never
    // derive an operation, component, address or body from incoming content.
    const val MESSAGES_VERSION = 16060010L
    private const val conversations = "content://com.android.mms.datamodel.MessagingContentProvider/conversations"
    private const val receiver = "com.android.mms/.datamodel.BugleNotifications\$NotificationButtonClickReceiver"

    private fun query(thread: Long): String {
        require(thread > 0)
        return "content query --uri $conversations --projection _id:message_id:custom_unread_count:sort_timestamp " +
            "--where 'sms_thread_id=$thread'"
    }

    fun conversation(thread: Long): MessagesThread? {
        val command = "row=\$(${query(thread)}) && " +
            "[ \"\$(echo \"\$row\" | wc -l)\" -eq 1 ] && echo \"\$row\""
        return result(command, 4_000, "SMS metadata")?.let(MessagesThread::parse)
    }

    fun markConversation(thread: Long, app: MessagesThread, rows: Set<InboxRow>): Boolean {
        require(rows.isNotEmpty() && rows.size <= 200 && rows.all { it.thread == thread })
        require(app.id > 0 && app.last > 0 && app.unread == rows.size && app.date == rows.maxOf { it.date })
        val snapshot = "Row: 0 _id=${app.id}, message_id=${app.last}, custom_unread_count=${app.unread}, sort_timestamp=${app.date}"
        val expected = rows.sortedBy { it.id }.mapIndexed { i, row ->
            "Row: $i _id=${row.id}, date=${row.date}"
        }.joinToString("\n")
        // Recheck role, build, unread set and native conversation immediately
        // before the action. Don't operate on a mixed SMS/MMS conversation.
        val script = """
            set -e
            test "$(cmd role get-role-holders --user 0 android.app.role.SMS)" = "$MESSAGES"
            cmd package list packages --show-versioncode --user 0 $MESSAGES | grep -Fxq 'package:$MESSAGES versionCode:$MESSAGES_VERSION'
            test "$(content query --uri content://mms/inbox --projection _id --where 'thread_id=$thread AND read=0')" = 'No result found.'
            test "$(content query --uri content://sms/inbox --projection _id:date --where 'thread_id=$thread AND read=0' --sort '_id ASC')" = '$expected'
            test "$(${query(thread)})" = '$snapshot'
            am broadcast --user 0 -n '$receiver' -a oplusos.intent.action.NOTIFICATION_BTN_ACTION --ei notification_banner_btn_type 0 --es click_action_conversation_id ${app.id} --es click_action_sms_id ${app.last} >/dev/null
            echo requested
        """.trimIndent()
        return result(script, 7_000, "SMS read") == "requested"
    }

    private fun run(context: Context, entry: Class<*>, args: String, timeout: Long, precondition: String = ""): String? {
        val apk = context.applicationInfo.sourceDir
        require(apk.matches(Regex("""/(data/app|system/priv-app)/[A-Za-z0-9~_./=+-]+\.apk""")))
        val command = precondition + "CLASSPATH='$apk' exec /system/bin/app_process /system/bin ${entry.name} $args"
        return result(command, timeout, entry.simpleName)
    }

    private fun result(command: String, timeout: Long, label: String): String? {
        val deadline = SystemClock.elapsedRealtime() + timeout
        val process = ProcessBuilder("su", "-c", command).start()
        try {
            process.outputStream.close()
            val input = process.inputStream
            while (input.available() == 0 && process.isAlive && SystemClock.elapsedRealtime() < deadline) {
                SystemClock.sleep(5)
            }
            if (input.available() > 0) return input.bufferedReader().use { it.readLine() }
            Log.w("AirCallSystem", "No result from $label")
            if (process.isAlive) process.destroyForcibly()
            return null
        } finally {
            process.inputStream.close()
            process.errorStream.close()
        }
    }
}
