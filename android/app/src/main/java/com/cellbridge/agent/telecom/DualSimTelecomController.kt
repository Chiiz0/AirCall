package com.cellbridge.agent.telecom

import android.annotation.SuppressLint
import android.content.Context
import android.net.Uri
import android.os.Bundle
import android.telecom.PhoneAccountHandle
import android.telecom.TelecomManager
import android.telephony.SubscriptionInfo
import android.telephony.SubscriptionManager
import android.telephony.TelephonyManager
import android.util.Log

data class SimAccountMeta(
    val subId: Int,
    val slotIndex: Int,
    val carrierName: String,
    val phoneNumber: String,
    val simLabel: String,
    val accountHandle: PhoneAccountHandle?
)

class DualSimTelecomController(private val context: Context) {

    private val telecomManager = context.getSystemService(TelecomManager::class.java)
    private val subscriptionManager = context.getSystemService(SubscriptionManager::class.java)
    private val telephonyManager = context.getSystemService(TelephonyManager::class.java)

    @SuppressLint("MissingPermission")
    fun listActiveSimAccounts(): List<SimAccountMeta> {
        val subs: List<SubscriptionInfo> = runCatching {
            subscriptionManager?.activeSubscriptionInfoList.orEmpty()
        }.getOrDefault(emptyList())

        val handles: List<PhoneAccountHandle> = runCatching {
            telecomManager?.callCapablePhoneAccounts.orEmpty()
        }.getOrDefault(emptyList())

        return subs.sortedBy { it.simSlotIndex }.map { sub ->
            val subId = sub.subscriptionId
            val slot = sub.simSlotIndex
            val matchedHandle = handles.firstOrNull { handle ->
                resolveSubIdForHandle(handle) == subId || handle.id.contains(subId.toString())
            }
            val carrier = sub.carrierName?.toString().orEmpty().ifBlank { "SIM ${slot + 1}" }
            val number = runCatching {
                subscriptionManager.getPhoneNumber(subId)
            }.getOrDefault("").ifBlank {
                @Suppress("DEPRECATION")
                sub.number.orEmpty()
            }
            SimAccountMeta(
                subId = subId,
                slotIndex = slot,
                carrierName = carrier,
                phoneNumber = number,
                simLabel = "SIM${slot + 1} $carrier",
                accountHandle = matchedHandle
            )
        }
    }

    @SuppressLint("MissingPermission")
    fun resolveSimForHandle(handle: PhoneAccountHandle?): SimAccountMeta? {
        if (handle == null) return listActiveSimAccounts().firstOrNull()
        val subId = resolveSubIdForHandle(handle)
        val accounts = listActiveSimAccounts()
        return accounts.firstOrNull { it.subId == subId }
            ?: accounts.firstOrNull { it.accountHandle == handle }
            ?: accounts.firstOrNull()
    }

    @SuppressLint("MissingPermission")
    fun placeOutgoingCall(calleeNumber: String, subId: Int = -1, slotIndex: Int = -1): Boolean {
        val cleaned = calleeNumber.trim()
        if (cleaned.isEmpty()) return false

        val accounts = listActiveSimAccounts()
        val target = when {
            subId > 0 -> accounts.firstOrNull { it.subId == subId }
            slotIndex >= 0 -> accounts.firstOrNull { it.slotIndex == slotIndex }
            else -> accounts.firstOrNull()
        } ?: accounts.firstOrNull()

        val extras = Bundle()
        target?.accountHandle?.let { handle ->
            extras.putParcelable(TelecomManager.EXTRA_PHONE_ACCOUNT_HANDLE, handle)
        }

        return runCatching {
            val uri = Uri.fromParts("tel", cleaned, null)
            telecomManager.placeCall(uri, extras)
            Log.i(TAG, "Placed outgoing call to $cleaned via subId=${target?.subId} (${target?.simLabel})")
            true
        }.getOrElse { err ->
            Log.e(TAG, "placeCall failed: ${err.message}", err)
            false
        }
    }

    @SuppressLint("MissingPermission")
    private fun resolveSubIdForHandle(handle: PhoneAccountHandle): Int {
        return runCatching {
            telephonyManager.getSubscriptionId(handle)
        }.getOrElse {
            handle.id.toIntOrNull() ?: SubscriptionManager.INVALID_SUBSCRIPTION_ID
        }
    }

    companion object {
        private const val TAG = "DualSimTelecom"
    }
}
