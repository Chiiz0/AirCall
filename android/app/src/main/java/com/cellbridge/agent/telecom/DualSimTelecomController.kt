package com.cellbridge.agent.telecom

import android.annotation.SuppressLint
import android.content.Context
import android.net.Uri
import android.os.Bundle
import android.telecom.PhoneAccount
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
    val iccidSuffix: String,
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

        val rawHandles: List<PhoneAccountHandle> = runCatching {
            telecomManager?.callCapablePhoneAccounts.orEmpty()
        }.getOrDefault(emptyList())
        val handles: List<PhoneAccountHandle> = rawHandles.filter { h ->
            val acct = runCatching { telecomManager?.getPhoneAccount(h) }.getOrNull()
            acct == null || !acct.hasCapabilities(PhoneAccount.CAPABILITY_SELF_MANAGED)
        }.ifEmpty { rawHandles }

        return subs.sortedBy { if (it.simSlotIndex >= 0) it.simSlotIndex else Int.MAX_VALUE }
            .mapIndexed { idx, sub ->
                val subId = sub.subscriptionId
                val rawSlot = sub.simSlotIndex
                val effectiveSlot = if (rawSlot >= 0) rawSlot else idx
                val iccidFull = runCatching { sub.iccId.orEmpty() }.getOrDefault("")
                val matchedIdx = selectBestHandleIndex(
                    targetSubId = subId,
                    targetIccid = iccidFull,
                    fallbackOrderIndex = idx,
                    totalSubs = subs.size,
                    handleCandidates = handles.map { h -> h.id to resolveSubIdForHandle(h) }
                )
                val matchedHandle = matchedIdx?.let { handles.getOrNull(it) }

                val isEsim = runCatching { sub.isEmbedded }.getOrDefault(false)
                val slotTag = if (isEsim && rawSlot < 0) "eSIM" else "SIM${effectiveSlot + 1}"
                val netCarrier = sub.carrierName?.toString()?.trim().orEmpty()
                val dispName = sub.displayName?.toString()?.trim().orEmpty()
                val carrier = formatSimCarrierLabel(dispName, netCarrier, slotTag)
                val number = runCatching {
                    subscriptionManager.getPhoneNumber(subId)
                }.getOrDefault("").ifBlank {
                    @Suppress("DEPRECATION")
                    sub.number.orEmpty()
                }
                val iccidSuffix = iccidFull.takeLast(4)
                SimAccountMeta(
                    subId = subId,
                    slotIndex = effectiveSlot,
                    carrierName = carrier,
                    phoneNumber = number,
                    simLabel = if (isEsim && !slotTag.contains("eSIM")) "$slotTag(eSIM) $carrier" else "$slotTag $carrier",
                    iccidSuffix = iccidSuffix,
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
    fun placeOutgoingCall(
        calleeNumber: String, subId: Int = -1, slotIndex: Int = -1, bridgeCallId: String? = null
    ): Boolean {
        val cleaned = calleeNumber.trim()
        if (cleaned.isEmpty()) return false

        val accounts = listActiveSimAccounts()
        if (accounts.isEmpty()) {
            Log.w(TAG, "No active SIM accounts available for placeOutgoingCall")
            return false
        }
        val target = when {
            subId >= 0 -> accounts.firstOrNull { it.subId == subId }
            slotIndex >= 0 -> accounts.firstOrNull { it.slotIndex == slotIndex }
            else -> accounts.firstOrNull()
        } ?: return false

        val extras = Bundle()
        if ((subId >= 0 || slotIndex >= 0) && target.accountHandle == null) return false
        target.accountHandle?.let { handle ->
            extras.putParcelable(TelecomManager.EXTRA_PHONE_ACCOUNT_HANDLE, handle)
        }

        return runCatching {
            val uri = Uri.fromParts("tel", cleaned, null)
            if (bridgeCallId != null) {
                extras.putBundle(TelecomManager.EXTRA_OUTGOING_CALL_EXTRAS, Bundle().apply {
                    putString(BridgeInCallService.EXTRA_BRIDGE_CALL_ID, bridgeCallId)
                })
                // Register only after SIM resolution, immediately before handing the call to Telecom.
                if (BridgeInCallService.hasActiveCalls() || telecomManager.isInCall ||
                    !BridgeInCallService.registerPendingOutboundCall(bridgeCallId, cleaned)
                ) return false
            }
            telecomManager.placeCall(uri, extras)
            Log.i(TAG, "Placed outgoing call via subId=${target.subId} (${target.simLabel})")
            true
        }.getOrElse { err ->
            if (bridgeCallId != null) BridgeInCallService.clearPendingOutboundCall(bridgeCallId)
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
        private val GENERIC_SIM_DISPLAY_REGEX = Regex("""^(sim|card|slot|卡)\s*[0-9]*$""", RegexOption.IGNORE_CASE)

        internal fun formatSimCarrierLabel(displayName: String, networkCarrier: String, fallbackSlotTag: String): String {
            val disp = displayName.trim()
            val net = networkCarrier.trim()
            val hasCustomDisp = disp.isNotEmpty() && !GENERIC_SIM_DISPLAY_REGEX.matches(disp)
            return when {
                hasCustomDisp && net.isNotEmpty() &&
                    !disp.contains(net, ignoreCase = true) &&
                    !net.contains(disp, ignoreCase = true) -> "$disp ($net)"
                net.isNotEmpty() -> net
                hasCustomDisp -> disp
                else -> fallbackSlotTag
            }
        }

        /**
         * Strictly matches a SIM subscription against Telecom PhoneAccountHandles without false-matching
         * single-digit `subId`s (e.g. `1`) inside 20-digit ICCIDs (`898601...`) or multi-digit `subId`s (`12`).
         */
        internal fun selectBestHandleIndex(
            targetSubId: Int,
            targetIccid: String,
            fallbackOrderIndex: Int,
            totalSubs: Int,
            handleCandidates: List<Pair<String, Int>>
        ): Int? {
            if (handleCandidates.isEmpty()) return null
            // 1. Authoritative TelephonyManager.getSubscriptionId(handle) match
            val byResolvedSub = handleCandidates.indexOfFirst { (_, resolvedSub) ->
                targetSubId >= 0 && resolvedSub == targetSubId
            }
            if (byResolvedSub >= 0) return byResolvedSub

            // 2. Full ICCID match (Samsung OneUI / Xiaomi / Pixel eSIM handles using ICCID strings)
            if (targetIccid.length >= 10) {
                val byIccid = handleCandidates.indexOfFirst { (id, resolved) ->
                    resolved < 0 && id.contains(targetIccid, ignoreCase = true)
                }
                if (byIccid >= 0) return byIccid
            }

            // 3. Exact ID or bounded token match on short non-ICCID handle IDs (e.g. "1" or "sub_1", never "12" or 20-digit ICCID!)
            if (targetSubId >= 0) {
                val subStr = targetSubId.toString()
                val tokenRegex = Regex("""(^|[^0-9])${Regex.escape(subStr)}([^0-9]|$)""")
                val byToken = handleCandidates.indexOfFirst { (id, resolved) ->
                    resolved < 0 && (id.equals(subStr, ignoreCase = true) || (id.length < 15 && tokenRegex.containsMatchIn(id)))
                }
                if (byToken >= 0) return byToken
            }

            // Use slot order only when no account reports a conflicting subscription.
            return fallbackOrderIndex.takeIf {
                handleCandidates.size == totalSubs && it in handleCandidates.indices &&
                    handleCandidates[it].second < 0
            }
        }
    }
}
