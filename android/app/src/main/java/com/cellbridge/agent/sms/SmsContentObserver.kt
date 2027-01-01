package com.cellbridge.agent.sms

import android.content.Context
import android.database.ContentObserver
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.Telephony
import android.util.Log
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicLong

/**
 * Watches `content://sms` provider tables using system `READ_SMS` privilege on a background executor.
 * Tracks monotonic `Telephony.Sms._ID` cursor (with arrival timestamp fallback) so read-state updates
 * on older inbox rows never re-emit phantom duplicate SMS messages after the 5s dedup window.
 */
class SmsContentObserver(
    private val context: Context,
    handler: Handler = Handler(Looper.getMainLooper())
) : ContentObserver(handler) {

    private val queryExecutor = Executors.newSingleThreadExecutor()
    private val lastObservedRowId = AtomicLong(-1L)
    private val fallbackMinTimestampMs = AtomicLong(System.currentTimeMillis() - 5_000L)

    fun register() {
        runCatching {
            queryExecutor.execute { seedInitialMaxRowId() }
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
        runCatching {
            queryExecutor.shutdownNow()
        }
    }

    override fun onChange(selfChange: Boolean, uri: Uri?) {
        super.onChange(selfChange, uri)
        runCatching {
            queryExecutor.execute { scanRecentInboxMessages() }
        }
    }

    private fun seedInitialMaxRowId() {
        runCatching {
            context.contentResolver.query(
                Telephony.Sms.Inbox.CONTENT_URI,
                arrayOf(Telephony.Sms._ID, Telephony.Sms.DATE),
                null,
                null,
                "${Telephony.Sms._ID} DESC LIMIT 1"
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val idIdx = cursor.getColumnIndex(Telephony.Sms._ID)
                    val dateIdx = cursor.getColumnIndex(Telephony.Sms.DATE)
                    if (idIdx >= 0) {
                        lastObservedRowId.compareAndSet(-1L, cursor.getLong(idIdx))
                    }
                    if (dateIdx >= 0) {
                        val ts = cursor.getLong(dateIdx)
                        if (ts > 0L) fallbackMinTimestampMs.set(ts)
                    }
                } else {
                    lastObservedRowId.compareAndSet(-1L, 0L)
                }
            }
        }.onFailure { err ->
            Log.w(TAG, "seedInitialMaxRowId fallback to timestamp cursor: ${err.message}")
        }
    }

    private fun scanRecentInboxMessages() {
        val minId = lastObservedRowId.get()
        val minTs = fallbackMinTimestampMs.get()
        runCatching {
            val projection = arrayOf(
                Telephony.Sms._ID,
                Telephony.Sms.ADDRESS,
                Telephony.Sms.BODY,
                Telephony.Sms.DATE,
                Telephony.Sms.SUBSCRIPTION_ID,
                Telephony.Sms.TYPE
            )
            val (selection, selectionArgs, sortOrder) = if (minId >= 0L) {
                Triple(
                    "${Telephony.Sms.TYPE} = ? AND ${Telephony.Sms._ID} > ?",
                    arrayOf(Telephony.Sms.MESSAGE_TYPE_INBOX.toString(), minId.toString()),
                    "${Telephony.Sms._ID} ASC"
                )
            } else {
                Triple(
                    "${Telephony.Sms.TYPE} = ? AND ${Telephony.Sms.DATE} > ?",
                    arrayOf(Telephony.Sms.MESSAGE_TYPE_INBOX.toString(), minTs.toString()),
                    "${Telephony.Sms.DATE} ASC"
                )
            }

            context.contentResolver.query(
                Telephony.Sms.Inbox.CONTENT_URI,
                projection,
                selection,
                selectionArgs,
                sortOrder
            )?.use { cursor ->
                val idIdx = cursor.getColumnIndex(Telephony.Sms._ID)
                val addrIdx = cursor.getColumnIndex(Telephony.Sms.ADDRESS)
                val bodyIdx = cursor.getColumnIndex(Telephony.Sms.BODY)
                val dateIdx = cursor.getColumnIndex(Telephony.Sms.DATE)
                val subIdx = cursor.getColumnIndex(Telephony.Sms.SUBSCRIPTION_ID)

                var maxId = minId
                var newestTs = minTs
                while (cursor.moveToNext()) {
                    val rowId = if (idIdx >= 0) cursor.getLong(idIdx) else -1L
                    val sender = if (addrIdx >= 0) cursor.getString(addrIdx).orEmpty() else ""
                    val body = if (bodyIdx >= 0) cursor.getString(bodyIdx).orEmpty() else ""
                    val dateMs = if (dateIdx >= 0) cursor.getLong(dateIdx) else System.currentTimeMillis()
                    val subId = if (subIdx >= 0) cursor.getInt(subIdx) else -1
                    if (rowId > maxId) maxId = rowId
                    if (dateMs > newestTs) newestTs = dateMs

                    SmsIngestHub.ingest(
                        context = context.applicationContext,
                        subId = subId,
                        sender = sender,
                        body = body,
                        timestampMs = dateMs,
                        isFlash = false
                    )
                }
                if (maxId > minId) {
                    lastObservedRowId.set(maxId)
                }
                if (newestTs > minTs) {
                    fallbackMinTimestampMs.set(newestTs)
                }
            }
        }.onFailure { err ->
            Log.w(TAG, "scanRecentInboxMessages error: ${err.message}")
        }
    }

    companion object {
        private const val TAG = "SmsContentObserver"
    }
}
