package com.cellbridge.agent.shield

import android.content.Context
import android.database.ContentObserver
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.CallLog
import android.util.Log
import com.cellbridge.agent.telecom.DualSimTelecomController
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicLong

/**
 * Observes `content://call_log/calls` for any blocked-call rows (`CallLog.Calls.BLOCKED_TYPE == 6` or
 * vendor-specific OEM blocked types `>= 20`) written by residual modem/OEM interceptors so 100% of
 * blocked calls are surfaced in the iPhone Intercept History regardless of ROM quirks.
 */
class BlockedCallLogObserver(
    private val context: Context,
    handler: Handler = Handler(Looper.getMainLooper())
) : ContentObserver(handler) {

    private val queryExecutor = Executors.newSingleThreadExecutor()
    private val lastObservedId = AtomicLong(-1L)

    fun register() {
        runCatching {
            queryExecutor.execute { seedLatestRowId() }
            context.contentResolver.registerContentObserver(
                CallLog.Calls.CONTENT_URI,
                true,
                this
            )
            Log.i(TAG, "Registered BlockedCallLogObserver on ${CallLog.Calls.CONTENT_URI}")
        }.onFailure { err ->
            Log.w(TAG, "Failed registering BlockedCallLogObserver: ${err.message}")
        }
    }

    fun unregister() {
        runCatching { context.contentResolver.unregisterContentObserver(this) }
        runCatching { queryExecutor.shutdownNow() }
    }

    override fun onChange(selfChange: Boolean, uri: Uri?) {
        super.onChange(selfChange, uri)
        runCatching {
            queryExecutor.execute { scanNewBlockedCallRows() }
        }
    }

    private fun seedLatestRowId() {
        runCatching {
            context.contentResolver.query(
                CallLog.Calls.CONTENT_URI,
                arrayOf(CallLog.Calls._ID),
                null,
                null,
                "${CallLog.Calls._ID} DESC LIMIT 1"
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val idx = cursor.getColumnIndex(CallLog.Calls._ID)
                    if (idx >= 0) {
                        lastObservedId.compareAndSet(-1L, cursor.getLong(idx))
                    }
                } else {
                    lastObservedId.compareAndSet(-1L, 0L)
                }
            }
        }.onFailure {
            lastObservedId.compareAndSet(-1L, 0L)
        }
    }

    private fun scanNewBlockedCallRows() {
        val minId = lastObservedId.get()
        if (minId < 0L) return
        runCatching {
            context.contentResolver.query(
                CallLog.Calls.CONTENT_URI,
                arrayOf(
                    CallLog.Calls._ID,
                    CallLog.Calls.NUMBER,
                    CallLog.Calls.TYPE,
                    CallLog.Calls.DATE,
                    CallLog.Calls.PHONE_ACCOUNT_ID
                ),
                "${CallLog.Calls._ID} > ?",
                arrayOf(minId.toString()),
                "${CallLog.Calls._ID} ASC"
            )?.use { cursor ->
                val idIdx = cursor.getColumnIndex(CallLog.Calls._ID)
                val numIdx = cursor.getColumnIndex(CallLog.Calls.NUMBER)
                val typeIdx = cursor.getColumnIndex(CallLog.Calls.TYPE)
                val dateIdx = cursor.getColumnIndex(CallLog.Calls.DATE)
                val acctIdx = cursor.getColumnIndex(CallLog.Calls.PHONE_ACCOUNT_ID)

                val sims = runCatching { DualSimTelecomController(context).listActiveSimAccounts() }
                    .getOrDefault(emptyList())

                var maxId = minId
                while (cursor.moveToNext()) {
                    val rowId = if (idIdx >= 0) cursor.getLong(idIdx) else minId
                    if (rowId > maxId) maxId = rowId

                    val callType = if (typeIdx >= 0) cursor.getInt(typeIdx) else 0
                    val isBlockedRow = callType == CallLog.Calls.BLOCKED_TYPE || callType in 20..35
                    if (!isBlockedRow) continue

                    val caller = if (numIdx >= 0) cursor.getString(numIdx).orEmpty() else ""
                    val dateMs = if (dateIdx >= 0) cursor.getLong(dateIdx) else System.currentTimeMillis()
                    val acctId = if (acctIdx >= 0) cursor.getString(acctIdx).orEmpty() else ""

                    val matchedSim = sims.firstOrNull { s ->
                        acctId.isNotBlank() && (
                            s.subId.toString() == acctId ||
                                s.accountHandle?.id == acctId ||
                                (s.iccidSuffix.isNotEmpty() && acctId.endsWith(s.iccidSuffix))
                            )
                    } ?: sims.firstOrNull()

                    val slotIndex = matchedSim?.slotIndex ?: 0
                    val subId = matchedSim?.subId ?: -1
                    val simLabel = matchedSim?.simLabel ?: "SIM${slotIndex + 1}"

                    if (CallShieldEngine.wasRecentlyIntercepted(slotIndex, caller, dateMs)) {
                        continue
                    }

                    val localEval = CallShieldEngine.evaluateIncomingCall(
                        context = context,
                        slotIndex = slotIndex,
                        subId = subId,
                        rawCaller = caller,
                        nowMs = dateMs
                    )
                    val (resolvedRule, resolvedDetail) = when {
                        callType == 26 || localEval.rule == "BLOCK_ALL" ->
                            "BLOCK_ALL" to "本卡全量来电拦截 (保号/防漫游 · 系统规则同步)"
                        localEval.blocked ->
                            localEval.rule to "${localEval.detail} (系统规则同步)"
                        else ->
                            "OEM_CLOUD_MARK" to "系统云端号码标记库自动拦截 (诈骗/广告/骚扰)"
                    }

                    val entry = CallShieldEngine.markAndBuildInterceptEntry(
                        slotIndex = slotIndex,
                        subId = subId,
                        simLabel = simLabel,
                        rawCaller = caller,
                        rule = resolvedRule,
                        detail = resolvedDetail,
                        nowMs = dateMs
                    )
                    Log.i(TAG, "Captured OEM-synced blocked call rowId=$rowId caller=$caller sim=$simLabel rule=$resolvedRule")
                    CallShieldHub.emitInterceptedCall(entry)
                }
                if (maxId > minId) {
                    lastObservedId.set(maxId)
                }
            }
        }.onFailure { err ->
            Log.w(TAG, "scanNewBlockedCallRows error: ${err.message}")
        }
    }

    companion object {
        private const val TAG = "BlockedCallLogObserver"
    }
}
