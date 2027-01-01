package com.cellbridge.agent.sms

import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.telephony.SmsManager
import android.telephony.SubscriptionManager
import android.util.Log
import com.cellbridge.agent.proto.v1.SmsDeliveryStatus
import com.cellbridge.agent.proto.v1.SmsOutbound
import com.cellbridge.agent.proto.v1.SmsSendResult
import com.cellbridge.agent.service.BridgeForegroundService
import com.cellbridge.agent.telecom.DualSimTelecomController
import java.util.ArrayDeque

object SmsDeliveryCallbacks {
    private const val MAX_EARLY_BUFFER = 64
    private val earlyResults = ArrayDeque<SmsSendResult>()

    @Volatile
    private var activeListener: ((SmsSendResult) -> Unit)? = null

    var onResult: ((SmsSendResult) -> Unit)?
        get() = activeListener
        set(value) {
            val drained = ArrayList<SmsSendResult>()
            synchronized(earlyResults) {
                activeListener = value
                if (value != null) {
                    while (earlyResults.isNotEmpty()) {
                        drained.add(earlyResults.removeFirst())
                    }
                }
            }
            if (value != null) {
                for (item in drained) {
                    value.invoke(item)
                }
            }
        }

    fun dispatch(context: Context, result: SmsSendResult) {
        val listener = synchronized(earlyResults) {
            val l = activeListener
            if (l == null) {
                if (earlyResults.size >= MAX_EARLY_BUFFER) {
                    earlyResults.removeFirst()
                }
                earlyResults.addLast(result)
            }
            l
        }
        if (listener != null) {
            listener.invoke(result)
        } else {
            runCatching { BridgeForegroundService.ensureRunning(context.applicationContext) }
        }
    }
}

/**
 * Dual-SIM multi-part SMS transmitter tracking carrier SENT and DELIVERED PendingIntents.
 */
class DualSimSmsSender(private val context: Context) {

    fun sendSms(outbound: SmsOutbound) {
        val msgId = outbound.msgId
        val recipient = outbound.recipient.trim()
        val body = outbound.body

        if (recipient.isEmpty() || body.isEmpty()) {
            SmsDeliveryCallbacks.dispatch(
                context,
                SmsSendResult.newBuilder()
                    .setMsgId(msgId)
                    .setStatus(SmsDeliveryStatus.SMS_DELIVERY_STATUS_FAILED)
                    .setErrorCode(-1)
                    .setErrorDetail("recipient or body empty")
                    .setTimestampMs(System.currentTimeMillis())
                    .build()
            )
            return
        }

        // Defense-in-depth idempotency guard: NEVER submit the same msgId to the cellular carrier twice!
        if (msgId.isNotBlank() && !markRecentlySubmitted(msgId)) {
            Log.i(TAG, "Ignoring duplicate outbound SMS submission for already-transmitted msgId=$msgId")
            return
        }

        runCatching {
            val activeSubIds = runCatching {
                DualSimTelecomController(context).listActiveSimAccounts().map { it.subId }
            }.getOrDefault(emptyList())
            val effectiveSubId = selectEffectiveSmsSubId(
                requestedSubId = outbound.subId,
                activeSubIds = activeSubIds,
                systemDefaultSmsSubId = SubscriptionManager.getDefaultSmsSubscriptionId()
            )
            val baseMgr = context.getSystemService(SmsManager::class.java)
            val hasValidSub = effectiveSubId >= 0 && effectiveSubId != SubscriptionManager.INVALID_SUBSCRIPTION_ID
            @Suppress("DEPRECATION")
            val smsManager: SmsManager = when {
                baseMgr != null && hasValidSub -> baseMgr.createForSubscriptionId(effectiveSubId)
                baseMgr != null -> baseMgr
                hasValidSub -> SmsManager.getSmsManagerForSubscriptionId(effectiveSubId)
                else -> SmsManager.getDefault()
            }

            val parts = smsManager.divideMessage(body)
            val sentIntents = ArrayList<PendingIntent>(parts.size)
            val deliveredIntents = ArrayList<PendingIntent>(parts.size)

            for (index in parts.indices) {
                val reqCodeBase = (msgId.hashCode() and 0x0FFFFFFF) + index
                val sentIntent = Intent(context, SmsDeliveryStatusReceiver::class.java).apply {
                    action = SmsDeliveryStatusReceiver.ACTION_SMS_SENT
                    putExtra(SmsDeliveryStatusReceiver.EXTRA_MSG_ID, msgId)
                    putExtra(SmsDeliveryStatusReceiver.EXTRA_PART_INDEX, index)
                    putExtra(SmsDeliveryStatusReceiver.EXTRA_TOTAL_PARTS, parts.size)
                }
                val deliveredIntent = Intent(context, SmsDeliveryStatusReceiver::class.java).apply {
                    action = SmsDeliveryStatusReceiver.ACTION_SMS_DELIVERED
                    putExtra(SmsDeliveryStatusReceiver.EXTRA_MSG_ID, msgId)
                    putExtra(SmsDeliveryStatusReceiver.EXTRA_PART_INDEX, index)
                    putExtra(SmsDeliveryStatusReceiver.EXTRA_TOTAL_PARTS, parts.size)
                }

                sentIntents.add(
                    PendingIntent.getBroadcast(
                        context,
                        reqCodeBase,
                        sentIntent,
                        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
                    )
                )
                deliveredIntents.add(
                    PendingIntent.getBroadcast(
                        context,
                        reqCodeBase + 10000,
                        deliveredIntent,
                        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
                    )
                )
            }

            // Use sendTextMessage for single-part SMS to avoid Concatenated-SMS UDH issues on Xiaomi/vivo/IMS stacks
            if (parts.size == 1) {
                smsManager.sendTextMessage(
                    recipient,
                    null,
                    parts[0],
                    sentIntents[0],
                    deliveredIntents[0]
                )
            } else {
                smsManager.sendMultipartTextMessage(
                    recipient,
                    null,
                    parts,
                    sentIntents,
                    deliveredIntents
                )
            }
            Log.i(TAG, "Submitted ${parts.size}-part SMS msgId=$msgId to $recipient on subId=$effectiveSubId (req=${outbound.subId})")
        }.onFailure { err ->
            Log.e(TAG, "sendMultipartTextMessage failed: ${err.message}", err)
            SmsDeliveryCallbacks.dispatch(
                context,
                SmsSendResult.newBuilder()
                    .setMsgId(msgId)
                    .setStatus(SmsDeliveryStatus.SMS_DELIVERY_STATUS_FAILED)
                    .setErrorCode(-2)
                    .setErrorDetail(err.message ?: "send exception")
                    .setTimestampMs(System.currentTimeMillis())
                    .build()
            )
        }
    }

    companion object {
        private const val TAG = "DualSimSmsSender"
        private const val MAX_SUBMITTED_CACHE = 512
        private val recentSubmittedMsgIds = java.util.LinkedHashSet<String>()

        @Synchronized
        internal fun markRecentlySubmitted(msgId: String): Boolean {
            if (!recentSubmittedMsgIds.add(msgId)) {
                return false
            }
            if (recentSubmittedMsgIds.size > MAX_SUBMITTED_CACHE) {
                val it = recentSubmittedMsgIds.iterator()
                if (it.hasNext()) {
                    it.next()
                    it.remove()
                }
            }
            return true
        }

        internal fun selectEffectiveSmsSubId(
            requestedSubId: Int,
            activeSubIds: List<Int>,
            systemDefaultSmsSubId: Int
        ): Int {
            if (activeSubIds.isEmpty()) return requestedSubId
            if (requestedSubId in activeSubIds) return requestedSubId
            if (systemDefaultSmsSubId in activeSubIds) return systemDefaultSmsSubId
            return activeSubIds.first()
        }
    }
}
