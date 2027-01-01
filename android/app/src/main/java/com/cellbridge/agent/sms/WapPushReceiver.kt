package com.cellbridge.agent.sms

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.provider.Telephony
import android.telephony.SubscriptionManager
import android.util.Log
import com.cellbridge.agent.service.BridgeForegroundService

/**
 * Receives WAP_PUSH_RECEIVED notifications (carrier MMS notification headers / push alerts)
 * and forwards metadata into SmsIngestHub so the user never misses a carrier MMS notification.
 */
class WapPushReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent?) {
        if (intent?.action != Telephony.Sms.Intents.WAP_PUSH_RECEIVED_ACTION) return
        val appCtx = context.applicationContext
        runCatching { BridgeForegroundService.ensureRunning(appCtx) }

        val subId = intent.getIntExtra(
            SubscriptionManager.EXTRA_SUBSCRIPTION_INDEX,
            intent.getIntExtra("subscription", SubscriptionManager.INVALID_SUBSCRIPTION_ID)
        )
        val slotHint = intent.getIntExtra(
            SubscriptionManager.EXTRA_SLOT_INDEX,
            intent.getIntExtra("slot", -1)
        )
        val data = intent.getByteArrayExtra("data")
        val readable = data?.let { extractPrintableText(it) }.orEmpty()
        Log.i("WapPushReceiver", "Received WAP push (${data?.size ?: 0} bytes) on subId=$subId slot=$slotHint")

        val summary = if (readable.isNotBlank()) {
            "[运营商彩信/推送通知] $readable"
        } else {
            "[运营商彩信通知] 收到一条彩信推送 (${data?.size ?: 0} bytes)"
        }
        SmsIngestHub.ingest(
            context = appCtx,
            subId = subId,
            sender = "WAP-PUSH",
            body = summary,
            timestampMs = System.currentTimeMillis(),
            isFlash = false,
            slotHint = slotHint
        )
    }

    private fun extractPrintableText(bytes: ByteArray): String {
        val sb = StringBuilder()
        for (b in bytes) {
            val c = b.toInt() and 0xFF
            if (c in 0x20..0x7E) {
                sb.append(c.toChar())
            } else if (sb.isNotEmpty() && sb.last() != ' ') {
                sb.append(' ')
            }
        }
        return sb.toString().trim().take(180)
    }
}
