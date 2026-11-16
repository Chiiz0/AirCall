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

object SmsDeliveryCallbacks {
    @Volatile
    var onResult: ((SmsSendResult) -> Unit)? = null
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
            SmsDeliveryCallbacks.onResult?.invoke(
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

        runCatching {
            val baseMgr = context.getSystemService(SmsManager::class.java)
            val smsManager = if (outbound.subId > 0 && outbound.subId != SubscriptionManager.INVALID_SUBSCRIPTION_ID) {
                baseMgr.createForSubscriptionId(outbound.subId)
            } else {
                baseMgr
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

            smsManager.sendMultipartTextMessage(
                recipient,
                null,
                parts,
                sentIntents,
                deliveredIntents
            )
            Log.i(TAG, "Submitted ${parts.size}-part SMS msgId=$msgId to $recipient on subId=${outbound.subId}")
        }.onFailure { err ->
            Log.e(TAG, "sendMultipartTextMessage failed: ${err.message}", err)
            SmsDeliveryCallbacks.onResult?.invoke(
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
    }
}
