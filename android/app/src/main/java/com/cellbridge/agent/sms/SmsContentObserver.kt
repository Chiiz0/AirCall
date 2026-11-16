package com.cellbridge.agent.sms

import android.content.Context
import android.database.ContentObserver
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.Telephony
import android.util.Log

/**
 * Watches content://sms provider tables using system READ_SMS privilege
 * to ensure 100% delivery of verification-code SMS messages alongside broadcast receivers.
 */
class SmsContentObserver(
    private val context: Context,
    handler: Handler = Handler(Looper.getMainLooper())
) : ContentObserver(handler) {

    @Volatile
    private var lastObservedTimestampMs: Long = System.currentTimeMillis() - 10_000L

    fun register() {
        runCatching {
            context.contentResolver.registerContentObserver(
                Telephony.Sms.CONTENT_URI,
                true,
                this
            )
            Log.i(TAG, "Registered SmsContentObserver on ${Telephony.Sms.CONTENT_URI}")
        }.onFailure { err ->
            Log.w(TAG, "Failed registering SmsContentObserver: ${err.message}")
        }
    }

    fun unregister() {
        runCatching {
            context.contentResolver.unregisterContentObserver(this)
        }
    }

    override fun onChange(selfChange: Boolean, uri: Uri?) {
        super.onChange(selfChange, uri)
        scanRecentInboxMessages()
    }

    private fun scanRecentInboxMessages() {
        val minTs = lastObservedTimestampMs
        runCatching {
            val projection = arrayOf(
                Telephony.Sms._ID,
                Telephony.Sms.ADDRESS,
                Telephony.Sms.BODY,
                Telephony.Sms.DATE,
                Telephony.Sms.SUBSCRIPTION_ID,
                Telephony.Sms.TYPE
            )
            val selection = "${Telephony.Sms.TYPE} = ? AND ${Telephony.Sms.DATE} >= ?"
            val selectionArgs = arrayOf(
                Telephony.Sms.MESSAGE_TYPE_INBOX.toString(),
                minTs.toString()
            )
            context.contentResolver.query(
                Telephony.Sms.Inbox.CONTENT_URI,
                projection,
                selection,
                selectionArgs,
                "${Telephony.Sms.DATE} ASC"
            )?.use { cursor ->
                val addrIdx = cursor.getColumnIndex(Telephony.Sms.ADDRESS)
                val bodyIdx = cursor.getColumnIndex(Telephony.Sms.BODY)
                val dateIdx = cursor.getColumnIndex(Telephony.Sms.DATE)
                val subIdx = cursor.getColumnIndex(Telephony.Sms.SUBSCRIPTION_ID)

                var newestTs = minTs
                while (cursor.moveToNext()) {
                    val sender = if (addrIdx >= 0) cursor.getString(addrIdx).orEmpty() else ""
                    val body = if (bodyIdx >= 0) cursor.getString(bodyIdx).orEmpty() else ""
                    val dateMs = if (dateIdx >= 0) cursor.getLong(dateIdx) else System.currentTimeMillis()
                    val subId = if (subIdx >= 0) cursor.getInt(subIdx) else -1
                    if (dateMs > newestTs) {
                        newestTs = dateMs
                    }
                    SmsIngestHub.ingest(
                        context = context.applicationContext,
                        subId = subId,
                        sender = sender,
                        body = body,
                        timestampMs = dateMs,
                        isFlash = false
                    )
                }
                lastObservedTimestampMs = newestTs
            }
        }.onFailure { err ->
            Log.w(TAG, "scanRecentInboxMessages error: ${err.message}")
        }
    }

    companion object {
        private const val TAG = "SmsContentObserver"
    }
}
