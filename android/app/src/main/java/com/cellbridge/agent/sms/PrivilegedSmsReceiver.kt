package com.cellbridge.agent.sms

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.provider.Telephony
import android.telephony.SmsMessage
import android.telephony.SubscriptionManager
import android.util.Log
import com.cellbridge.agent.proto.v1.SmsInbound
import com.cellbridge.agent.service.BridgeForegroundService
import com.cellbridge.agent.telecom.DualSimTelecomController
import java.util.ArrayDeque
import java.util.UUID

object SmsIngestHub {
    private const val MAX_EARLY_BUFFER = 64
    private val deduplicator = SmsDeduplicator()
    private val earlyBuffer = ArrayDeque<SmsInbound>()

    @Volatile
    private var activeListener: ((SmsInbound) -> Unit)? = null

    var listener: ((SmsInbound) -> Unit)?
        get() = activeListener
        set(value) {
            val drained = ArrayList<SmsInbound>()
            synchronized(earlyBuffer) {
                activeListener = value
                if (value != null) {
                    while (earlyBuffer.isNotEmpty()) {
                        drained.add(earlyBuffer.removeFirst())
                    }
                }
            }
            if (value != null) {
                for (msg in drained) {
                    value.invoke(msg)
                }
            }
        }

    fun ingest(
        context: Context,
        subId: Int,
        sender: String,
        body: String,
        timestampMs: Long,
        isFlash: Boolean,
        slotHint: Int = -1
    ) {
        if (body.isEmpty()) return
        val localNowMs = System.currentTimeMillis()
        // Always deduplicate against local device arrival wall-clock so carrier SMSC clock skew
        // between SMS_RECEIVED PDU and SmsContentObserver never causes duplicate deliveries!
        if (!deduplicator.shouldAccept(sender, body, localNowMs)) {
            return
        }

        val displayTs = if (timestampMs > 0 && kotlin.math.abs(localNowMs - timestampMs) <= 86_400_000L) {
            timestampMs
        } else {
            localNowMs
        }

        val sims = runCatching {
            DualSimTelecomController(context).listActiveSimAccounts()
        }.getOrDefault(emptyList())

        val matched = when {
            subId >= 0 -> sims.firstOrNull { it.subId == subId }
            else -> null
        } ?: (if (slotHint >= 0) sims.firstOrNull { it.slotIndex == slotHint } else null)
            ?: sims.firstOrNull()

        val resolvedSubId = matched?.subId ?: subId
        val slotIndex = matched?.slotIndex ?: slotHint.coerceAtLeast(0)
        val simLabel = matched?.simLabel ?: "SIM${slotIndex + 1}"

        val protoMsg = SmsInbound.newBuilder()
            .setMsgId(UUID.randomUUID().toString())
            .setSubId(resolvedSubId)
            .setSlotIndex(slotIndex)
            .setSimLabel(simLabel)
            .setSender(sender.ifBlank { "Unknown" })
            .setBody(body)
            .setTimestampMs(displayTs)
            .setIsFlashSms(isFlash)
            .build()

        Log.i("SmsIngestHub", "Ingested inbound SMS msgId=${protoMsg.msgId} sim=$simLabel from=$sender flash=$isFlash")
        val target = synchronized(earlyBuffer) {
            val l = activeListener
            if (l == null) {
                if (earlyBuffer.size >= MAX_EARLY_BUFFER) {
                    earlyBuffer.removeFirst()
                }
                earlyBuffer.addLast(protoMsg)
            }
            l
        }
        if (target != null) {
            target.invoke(protoMsg)
        } else {
            runCatching { BridgeForegroundService.ensureRunning(context) }
        }
    }
}

class PrivilegedSmsReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent?) {
        if (intent?.action != Telephony.Sms.Intents.SMS_RECEIVED_ACTION) return
        val appCtx = context.applicationContext
        runCatching { BridgeForegroundService.ensureRunning(appCtx) }

        val extras = intent.extras ?: return
        val format = extras.getString("format")
        @Suppress("DEPRECATION")
        val pdus = extras.get("pdus") as? Array<*> ?: return

        val subId = intent.getIntExtra(
            SubscriptionManager.EXTRA_SUBSCRIPTION_INDEX,
            intent.getIntExtra("subscription", SubscriptionManager.INVALID_SUBSCRIPTION_ID)
        )
        val slotHint = intent.getIntExtra(
            SubscriptionManager.EXTRA_SLOT_INDEX,
            intent.getIntExtra("slot", -1)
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
            SmsIngestHub.ingest(appCtx, subId, sender, fullBody, ts, isFlash, slotHint = slotHint)
        }
    }
}
