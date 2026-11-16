package com.cellbridge.agent.sms

import android.app.Activity
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import com.cellbridge.agent.proto.v1.SmsDeliveryStatus
import com.cellbridge.agent.proto.v1.SmsSendResult
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger

class SmsDeliveryStatusReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent?) {
        val action = intent?.action ?: return
        val msgId = intent.getStringExtra(EXTRA_MSG_ID) ?: return
        val totalParts = intent.getIntExtra(EXTRA_TOTAL_PARTS, 1).coerceAtLeast(1)
        val errorCode = intent.getIntExtra("errorCode", 0)

        when (action) {
            ACTION_SMS_SENT -> {
                if (resultCode == Activity.RESULT_OK) {
                    val count = sentPartCounter
                        .computeIfAbsent(msgId) { AtomicInteger(0) }
                        .incrementAndGet()
                    if (count >= totalParts) {
                        sentPartCounter.remove(msgId)
                        SmsDeliveryCallbacks.onResult?.invoke(
                            SmsSendResult.newBuilder()
                                .setMsgId(msgId)
                                .setStatus(SmsDeliveryStatus.SMS_DELIVERY_STATUS_SENT_TO_CARRIER)
                                .setTimestampMs(System.currentTimeMillis())
                                .build()
                        )
                    }
                } else {
                    sentPartCounter.remove(msgId)
                    SmsDeliveryCallbacks.onResult?.invoke(
                        SmsSendResult.newBuilder()
                            .setMsgId(msgId)
                            .setStatus(SmsDeliveryStatus.SMS_DELIVERY_STATUS_FAILED)
                            .setErrorCode(resultCode)
                            .setErrorDetail("carrierErrorCode=$errorCode resultCode=$resultCode")
                            .setTimestampMs(System.currentTimeMillis())
                            .build()
                    )
                }
            }

            ACTION_SMS_DELIVERED -> {
                if (resultCode == Activity.RESULT_OK) {
                    val count = deliveredPartCounter
                        .computeIfAbsent(msgId) { AtomicInteger(0) }
                        .incrementAndGet()
                    if (count >= totalParts) {
                        deliveredPartCounter.remove(msgId)
                        SmsDeliveryCallbacks.onResult?.invoke(
                            SmsSendResult.newBuilder()
                                .setMsgId(msgId)
                                .setStatus(SmsDeliveryStatus.SMS_DELIVERY_STATUS_DELIVERED)
                                .setTimestampMs(System.currentTimeMillis())
                                .build()
                        )
                    }
                }
            }
        }
    }

    companion object {
        const val ACTION_SMS_SENT = "com.cellbridge.agent.SMS_SENT_STATUS"
        const val ACTION_SMS_DELIVERED = "com.cellbridge.agent.SMS_DELIVERED_STATUS"
        const val EXTRA_MSG_ID = "msg_id"
        const val EXTRA_PART_INDEX = "part_index"
        const val EXTRA_TOTAL_PARTS = "total_parts"

        private val sentPartCounter = ConcurrentHashMap<String, AtomicInteger>()
        private val deliveredPartCounter = ConcurrentHashMap<String, AtomicInteger>()
    }
}
