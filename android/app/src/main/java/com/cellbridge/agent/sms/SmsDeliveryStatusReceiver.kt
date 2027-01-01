package com.cellbridge.agent.sms

import android.app.Activity
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.telephony.SmsMessage
import com.cellbridge.agent.proto.v1.SmsDeliveryStatus
import com.cellbridge.agent.proto.v1.SmsSendResult
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger

class SmsDeliveryStatusReceiver : BroadcastReceiver() {

    enum class CarrierReportOutcome {
        DELIVERED,
        PENDING,
        FAILED
    }

    override fun onReceive(context: Context, intent: Intent?) {
        val action = intent?.action ?: return
        val msgId = intent.getStringExtra(EXTRA_MSG_ID) ?: return
        val totalParts = intent.getIntExtra(EXTRA_TOTAL_PARTS, 1).coerceAtLeast(1)
        val errorCode = intent.getIntExtra("errorCode", 0)
        val appCtx = context.applicationContext

        when (action) {
            ACTION_SMS_SENT -> {
                if (failedReported.contains(msgId)) return
                if (resultCode == Activity.RESULT_OK) {
                    if (sentPartCounter.size > MAX_TRACKED_MESSAGES) sentPartCounter.clear()
                    val count = sentPartCounter
                        .computeIfAbsent(msgId) { AtomicInteger(0) }
                        .incrementAndGet()
                    if (count >= totalParts) {
                        sentPartCounter.remove(msgId)
                        SmsDeliveryCallbacks.dispatch(
                            appCtx,
                            SmsSendResult.newBuilder()
                                .setMsgId(msgId)
                                .setStatus(SmsDeliveryStatus.SMS_DELIVERY_STATUS_SENT_TO_CARRIER)
                                .setTimestampMs(System.currentTimeMillis())
                                .build()
                        )
                    }
                } else {
                    sentPartCounter.remove(msgId)
                    deliveredPartCounter.remove(msgId)
                    reportTerminalFailure(appCtx, msgId, resultCode, "carrierErrorCode=$errorCode resultCode=$resultCode")
                }
            }

            ACTION_SMS_DELIVERED -> {
                if (failedReported.contains(msgId)) return
                val rawPdu = intent.getByteArrayExtra("pdu")
                val tpStatus = if (rawPdu != null && rawPdu.isNotEmpty()) {
                    runCatching {
                        SmsMessage.createFromPdu(rawPdu, intent.getStringExtra("format"))?.status
                    }.getOrNull()
                } else {
                    null
                }
                when (classifyCarrierDeliveryStatus(resultCode, tpStatus)) {
                    CarrierReportOutcome.DELIVERED -> {
                        if (deliveredPartCounter.size > MAX_TRACKED_MESSAGES) deliveredPartCounter.clear()
                        val count = deliveredPartCounter
                            .computeIfAbsent(msgId) { AtomicInteger(0) }
                            .incrementAndGet()
                        if (count >= totalParts) {
                            deliveredPartCounter.remove(msgId)
                            SmsDeliveryCallbacks.dispatch(
                                appCtx,
                                SmsSendResult.newBuilder()
                                    .setMsgId(msgId)
                                    .setStatus(SmsDeliveryStatus.SMS_DELIVERY_STATUS_DELIVERED)
                                    .setTimestampMs(System.currentTimeMillis())
                                    .build()
                            )
                        }
                    }
                    CarrierReportOutcome.PENDING -> {
                        // Carrier SMSC is still retrying delivery; wait for final status report PDU.
                    }
                    CarrierReportOutcome.FAILED -> {
                        deliveredPartCounter.remove(msgId)
                        reportTerminalFailure(
                            appCtx,
                            msgId,
                            tpStatus ?: resultCode,
                            "deliveryReportFailed tpStatus=${tpStatus ?: -1} resultCode=$resultCode"
                        )
                    }
                }
            }
        }
    }

    private fun reportTerminalFailure(context: Context, msgId: String, code: Int, detail: String) {
        if (failedReported.add(msgId)) {
            if (failedReported.size > MAX_TRACKED_MESSAGES) failedReported.clear()
            SmsDeliveryCallbacks.dispatch(
                context,
                SmsSendResult.newBuilder()
                    .setMsgId(msgId)
                    .setStatus(SmsDeliveryStatus.SMS_DELIVERY_STATUS_FAILED)
                    .setErrorCode(code)
                    .setErrorDetail(detail)
                    .setTimestampMs(System.currentTimeMillis())
                    .build()
            )
        }
    }

    companion object {
        const val ACTION_SMS_SENT = "com.cellbridge.agent.SMS_SENT_STATUS"
        const val ACTION_SMS_DELIVERED = "com.cellbridge.agent.SMS_DELIVERED_STATUS"
        const val EXTRA_MSG_ID = "msg_id"
        const val EXTRA_PART_INDEX = "part_index"
        const val EXTRA_TOTAL_PARTS = "total_parts"
        private const val MAX_TRACKED_MESSAGES = 512

        private val sentPartCounter = ConcurrentHashMap<String, AtomicInteger>()
        private val deliveredPartCounter = ConcurrentHashMap<String, AtomicInteger>()
        private val failedReported = ConcurrentHashMap.newKeySet<String>()

        /**
         * Classifies GSM 03.40 / 3GPP2 SMS Status-Report `TP-Status` values:
         * - `0x00..0x1F`: Short message received by SME (Delivered)
         * - `0x20..0x3F`: Temporary error, SC still trying to transfer (Pending)
         * - `>= 0x40`: Permanent error / SC is not making any more transfer attempts (Failed)
         */
        internal fun classifyCarrierDeliveryStatus(resultCode: Int, tpStatus: Int?): CarrierReportOutcome {
            if (resultCode != Activity.RESULT_OK) return CarrierReportOutcome.FAILED
            val st = tpStatus ?: return CarrierReportOutcome.DELIVERED
            if (st < 0) return CarrierReportOutcome.DELIVERED
            return when {
                st >= 0x40 -> CarrierReportOutcome.FAILED
                st >= 0x20 -> CarrierReportOutcome.PENDING
                else -> CarrierReportOutcome.DELIVERED
            }
        }
    }
}
