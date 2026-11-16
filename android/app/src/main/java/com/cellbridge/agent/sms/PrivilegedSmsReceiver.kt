package com.cellbridge.agent.sms

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.provider.Telephony
import android.telephony.SmsMessage
import android.telephony.SubscriptionManager
import android.util.Log
import com.cellbridge.agent.proto.v1.SmsInbound
import com.cellbridge.agent.telecom.DualSimTelecomController
import java.util.UUID

object SmsIngestHub {
    private val deduplicator = SmsDeduplicator()

    @Volatile
    var listener: ((SmsInbound) -> Unit)? = null

    fun ingest(
        context: Context,
        subId: Int,
        sender: String,
        body: String,
        timestampMs: Long,
        isFlash: Boolean
    ) {
        if (body.isEmpty()) return
        val ts = if (timestampMs > 0) timestampMs else System.currentTimeMillis()
        if (!deduplicator.shouldAccept(sender, body, ts)) {
            return
        }

        val sims = runCatching {
            DualSimTelecomController(context).listActiveSimAccounts()
        }.getOrDefault(emptyList())

        val matched = sims.firstOrNull { it.subId == subId } ?: sims.firstOrNull()
        val resolvedSubId = matched?.subId ?: subId
        val slotIndex = matched?.slotIndex ?: 0
        val simLabel = matched?.simLabel ?: "SIM${slotIndex + 1}"

        val protoMsg = SmsInbound.newBuilder()
            .setMsgId(UUID.randomUUID().toString())
            .setSubId(resolvedSubId)
            .setSlotIndex(slotIndex)
            .setSimLabel(simLabel)
            .setSender(sender.ifBlank { "Unknown" })
            .setBody(body)
            .setTimestampMs(ts)
            .setIsFlashSms(isFlash)
            .build()

        Log.i("SmsIngestHub", "Ingested inbound SMS msgId=${protoMsg.msgId} sim=$simLabel from=$sender flash=$isFlash")
        listener?.invoke(protoMsg)
    }
}

class PrivilegedSmsReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent?) {
        if (intent?.action != Telephony.Sms.Intents.SMS_RECEIVED_ACTION) return

        val extras = intent.extras ?: return
        val format = extras.getString("format")
        @Suppress("DEPRECATION")
        val pdus = extras.get("pdus") as? Array<*> ?: return

        val subId = intent.getIntExtra(
            SubscriptionManager.EXTRA_SUBSCRIPTION_INDEX,
            intent.getIntExtra("subscription", SubscriptionManager.INVALID_SUBSCRIPTION_ID)
        )

        val parts = pdus.mapNotNull { raw ->
            val bytes = raw as? ByteArray ?: return@mapNotNull null
            SmsMessage.createFromPdu(bytes, format)
        }
        if (parts.isEmpty()) return

        // Group multi-part SMS segments by originating address
        val bySender = parts.groupBy { it.displayOriginatingAddress.orEmpty() }
        for ((sender, msgs) in bySender) {
            val fullBody = msgs.joinToString(separator = "") { it.displayMessageBody.orEmpty() }
            val ts = msgs.first().timestampMillis.takeIf { it > 0 } ?: System.currentTimeMillis()
            val isFlash = msgs.any { it.messageClass == SmsMessage.MessageClass.CLASS_0 }
            SmsIngestHub.ingest(context.applicationContext, subId, sender, fullBody, ts, isFlash)
        }
    }
}
