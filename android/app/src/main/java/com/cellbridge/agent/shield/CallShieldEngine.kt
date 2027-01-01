package com.cellbridge.agent.shield

import android.app.role.RoleManager
import android.content.Context
import android.net.Uri
import android.provider.ContactsContract
import android.provider.Settings
import android.util.Base64
import android.util.Log
import com.cellbridge.agent.proto.v1.CallLogEntry
import com.cellbridge.agent.proto.v1.CallShieldPolicy
import com.cellbridge.agent.proto.v1.CallState
import com.cellbridge.agent.proto.v1.HangupReason
import com.cellbridge.agent.proto.v1.SimShieldRule
import java.security.MessageDigest
import java.util.Calendar
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit

data class ShieldDecision(
    val blocked: Boolean,
    val rule: String = "",
    val detail: String = ""
)

data class LocalScreeningEvaluation(
    val decision: ShieldDecision,
    val eligibleForCloudLookup: Boolean
)

object CallShieldHub {
    @Volatile
    var onIntercepted: ((CallLogEntry) -> Unit)? = null

    @Volatile
    var onMigratedPolicyReady: ((CallShieldPolicy) -> Unit)? = null

    fun emitInterceptedCall(entry: CallLogEntry) {
        onIntercepted?.invoke(entry)
    }
}

/**
 * OS-independent, cross-OEM Dual-SIM Call Shield Engine.
 * Works identically across AOSP, Pixel, ColorOS/OxygenOS, Xiaomi HyperOS/MIUI, Samsung OneUI, vivo, Honor & LineageOS.
 */
object CallShieldEngine {
    private const val TAG = "CallShieldEngine"
    private const val PREFS_NAME = "cellbridge_call_shield_cfg"
    private const val KEY_POLICY_PROTO_B64 = "policy_proto_b64"
    private const val KEY_PENDING_OEM_UPLOAD = "pending_oem_policy_upload"
    private const val KEY_UNCONFIRMED_OEM_MUTATION = "unconfirmed_oem_mutation"
    private const val KEY_LAST_SERVER_UPDATED_AT_MS = "last_server_updated_at_ms"

    const val REPEATED_CALL_WINDOW_MS = 3 * 60 * 1000L
    private const val INTERCEPT_DEDUP_WINDOW_MS = 12_000L

    private val recentCallAttempts = ConcurrentHashMap<String, Long>()
    private val recentlyIntercepted = ConcurrentHashMap<String, Long>()

    @Volatile
    private var cachedPolicy: CallShieldPolicy? = null

    private fun prefs(context: Context) =
        (context.createDeviceProtectedStorageContext() ?: context)
            .getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)

    fun defaultSimRule(slotIndex: Int, subId: Int = 0): SimShieldRule =
        SimShieldRule.newBuilder()
            .setSlotIndex(slotIndex)
            .setSubId(subId)
            .setEnabled(true)
            .setBlockAllIncoming(false)
            .setBlockAnonymous(true)
            .setBlockStrangers(false)
            .setBlockMarketing(true)
            .setBlockVirtualOperators(true)
            .setBlockInternational(false)
            .setAllowRepeatedCalls(true)
            .setQuietHoursEnabled(false)
            .setQuietStartMinute(23 * 60)
            .setQuietEndMinute(8 * 60)
            .build()

    fun defaultPolicy(): CallShieldPolicy =
        CallShieldPolicy.newBuilder()
            .setEnabled(false)
            .addSimRules(defaultSimRule(0))
            .addSimRules(defaultSimRule(1))
            .setCloudLookupEnabled(true)
            .setFederatedLearningEnabled(true)
            .setFeedRefreshIntervalHours(12)
            .build()

    fun sanitizePolicy(policy: CallShieldPolicy?): CallShieldPolicy {
        if (policy == null) return defaultPolicy()
        val bySlot = LinkedHashMap<Int, SimShieldRule>()
        for (r in policy.simRulesList) {
            val slot = r.slotIndex.coerceAtLeast(0)
            val qStart = if (r.quietStartMinute in 0..1439) r.quietStartMinute else 23 * 60
            val qEnd = if (r.quietEndMinute in 0..1439) r.quietEndMinute else 8 * 60
            if (!bySlot.containsKey(slot)) {
                bySlot[slot] = r.toBuilder()
                    .setSlotIndex(slot)
                    .setQuietStartMinute(qStart)
                    .setQuietEndMinute(qEnd)
                    .build()
            }
        }
        for (mustSlot in listOf(0, 1)) {
            if (!bySlot.containsKey(mustSlot)) {
                bySlot[mustSlot] = defaultSimRule(mustSlot)
            }
        }
        val refreshHours = if (policy.feedRefreshIntervalHours in 1..168) policy.feedRefreshIntervalHours else 12
        return CallShieldPolicy.newBuilder()
            .setEnabled(policy.enabled)
            .addAllSimRules(bySlot.values)
            .addAllWhitelistNumbers(policy.whitelistNumbersList.map { it.trim() }.filter { it.isNotEmpty() }.distinct())
            .addAllBlacklistNumbers(policy.blacklistNumbersList.map { it.trim() }.filter { it.isNotEmpty() }.distinct())
            .addAllBlockedPrefixes(policy.blockedPrefixesList.map { it.trim() }.filter { it.isNotEmpty() }.distinct())
            .addAllContactHashes(policy.contactHashesList.map { it.trim().lowercase() }.filter { it.isNotEmpty() }.distinct())
            .setUpdatedAtMs(policy.updatedAtMs)
            .setCloudLookupEnabled(if (policy.updatedAtMs == 0L && !policy.cloudLookupEnabled) true else policy.cloudLookupEnabled)
            .setFederatedLearningEnabled(if (policy.updatedAtMs == 0L && !policy.federatedLearningEnabled) true else policy.federatedLearningEnabled)
            .addAllRemoteFeedUrls(policy.remoteFeedUrlsList.map { it.trim() }.filter { it.isNotEmpty() }.distinct())
            .setFeedRefreshIntervalHours(refreshHours)
            .setCustomLookupWebhookUrl(policy.customLookupWebhookUrl.trim())
            .setCloudIntelTotalCount(policy.cloudIntelTotalCount)
            .setCloudIntelFederatedCount(policy.cloudIntelFederatedCount)
            .setLastFeedSyncAtMs(policy.lastFeedSyncAtMs)
            .setLastFeedSyncStatus(policy.lastFeedSyncStatus)
            .build()
    }

    fun loadPolicy(context: Context): CallShieldPolicy {
        cachedPolicy?.let { return it }
        val rawB64 = prefs(context).getString(KEY_POLICY_PROTO_B64, null)
        val loaded = if (!rawB64.isNullOrBlank()) {
            runCatching {
                val bytes = Base64.decode(rawB64, Base64.DEFAULT)
                sanitizePolicy(CallShieldPolicy.parseFrom(bytes))
            }.getOrElse { defaultPolicy() }
        } else {
            defaultPolicy()
        }
        cachedPolicy = loaded
        return loaded
    }

    fun saveRemotePolicy(
        context: Context,
        incoming: CallShieldPolicy,
        syncToOem: Boolean = true,
        fromRemoteServer: Boolean = false,
        onBeforeOemWrite: (() -> Unit)? = null
    ) {
        val p = prefs(context)
        if (fromRemoteServer) {
            val lastServerTs = p.getLong(KEY_LAST_SERVER_UPDATED_AT_MS, 0L)
            val hasUnconfirmedOem = p.getBoolean(KEY_UNCONFIRMED_OEM_MUTATION, false)
            if (hasUnconfirmedOem && incoming.updatedAtMs in 1L..lastServerTs) {
                Log.i(TAG, "Ignoring stale reconnect policy_sync (${incoming.updatedAtMs} <= $lastServerTs) while OEM mutation is pending")
                return
            }
        }
        val prevLocal = loadPolicy(context)
        val clean = sanitizePolicy(incoming)
        val semanticallyChanged = prevLocal.updatedAtMs == 0L ||
            OemHarassmentSyncBridge.policySemanticSignature(clean) != OemHarassmentSyncBridge.policySemanticSignature(prevLocal)

        cachedPolicy = clean
        val b64 = Base64.encodeToString(clean.toByteArray(), Base64.NO_WRAP)
        val editor = p.edit()
            .putString(KEY_POLICY_PROTO_B64, b64)
            .putBoolean(KEY_PENDING_OEM_UPLOAD, false)
            .putBoolean(KEY_UNCONFIRMED_OEM_MUTATION, false)
        if (fromRemoteServer && clean.updatedAtMs > 0L) {
            editor.putLong(KEY_LAST_SERVER_UPDATED_AT_MS, clean.updatedAtMs)
        }
        editor.apply()
        if (syncToOem && semanticallyChanged) {
            onBeforeOemWrite?.invoke()
            runCatching { OemHarassmentSyncBridge.pushPolicyToOemSystem(context, clean) }
                .onFailure { Log.w(TAG, "pushPolicyToOemSystem warning: ${it.message}") }
        }
        Log.i(TAG, "Applied CallShieldPolicy (enabled=${clean.enabled}, changed=$semanticallyChanged, updatedAt=${clean.updatedAtMs})")
    }

    internal fun updateLocalCachedPolicyFromOem(context: Context, fromOem: CallShieldPolicy) {
        val clean = sanitizePolicy(fromOem)
        cachedPolicy = clean
        val b64 = Base64.encodeToString(clean.toByteArray(), Base64.NO_WRAP)
        prefs(context).edit()
            .putString(KEY_POLICY_PROTO_B64, b64)
            .putBoolean(KEY_PENDING_OEM_UPLOAD, true)
            .putBoolean(KEY_UNCONFIRMED_OEM_MUTATION, true)
            .apply()
    }

    fun setLocalMasterEnabled(context: Context, enabled: Boolean): CallShieldPolicy {
        val updated = loadPolicy(context).toBuilder()
            .setEnabled(enabled)
            .setUpdatedAtMs(System.currentTimeMillis())
            .build()
        saveRemotePolicy(context, updated, syncToOem = true)
        return updated
    }

    fun consumePendingOemSyncedPolicy(context: Context): CallShieldPolicy? {
        val p = prefs(context)
        if (!p.getBoolean(KEY_PENDING_OEM_UPLOAD, false)) return null
        p.edit().putBoolean(KEY_PENDING_OEM_UPLOAD, false).apply()
        return loadPolicy(context)
    }

    fun isCallScreeningRoleHeld(context: Context): Boolean {
        val rm = context.getSystemService(RoleManager::class.java) ?: return false
        return runCatching { rm.isRoleHeld(RoleManager.ROLE_CALL_SCREENING) }.getOrDefault(false)
    }

    /**
     * Claims AOSP `ROLE_CALL_SCREENING` via root (when available) so CellBridge provides universal
     * system-level screening across all Android 13+ ROMs, while [OemHarassmentSyncBridge] continuously
     * synchronizes rules & lists with ColorOS / AOSP system blockers when present.
     */
    fun ensureSystemCallScreeningRole(context: Context) {
        if (!isCallScreeningRoleHeld(context)) {
            val pkg = context.packageName
            execRoot("cmd role add-role-holder --user 0 android.app.role.CALL_SCREENING $pkg 0 >/dev/null 2>&1")
            Log.i(TAG, "Claimed AOSP ROLE_CALL_SCREENING: held=${isCallScreeningRoleHeld(context)}")
        }
        // If we already have a configured policy (e.g. pushed from iPhone), ensure ColorOS mirrors it immediately.
        val cur = loadPolicy(context)
        if (cur.updatedAtMs > 0L) {
            runCatching { OemHarassmentSyncBridge.pushPolicyToOemSystem(context, cur) }
        }
    }

    private fun execRoot(cmd: String): Boolean {
        return runCatching {
            val proc = ProcessBuilder("su", "-c", cmd).redirectErrorStream(true).start()
            proc.waitFor(5, TimeUnit.SECONDS) && proc.exitValue() == 0
        }.getOrDefault(false)
    }

    // --- Pure Deterministic Rule Evaluation ---

    fun normalizePhoneNumber(raw: String): String {
        val trimmed = raw.trim()
        val sb = StringBuilder()
        for ((idx, ch) in trimmed.withIndex()) {
            if (ch in '0'..'9') {
                sb.append(ch)
            } else if (ch == '+' && idx == 0) {
                sb.append(ch)
            }
        }
        val s = sb.toString()
        if (s.startsWith("+86") && s.length > 6) return s.substring(3)
        if (s.startsWith("0086") && s.length > 7) return s.substring(4)
        return s
    }

    fun contactNumberHashes(raw: String): List<String> {
        return phoneMatchKeys(raw).map { key ->
            val digest = MessageDigest.getInstance("SHA-256")
                .digest(("cb-contact-v1:$key").toByteArray(Charsets.UTF_8))
            val hex = StringBuilder(16)
            for (i in 0 until 8) {
                hex.append(String.format("%02x", digest[i]))
            }
            hex.toString()
        }
    }

    internal fun phoneMatchKeys(raw: String): List<String> {
        val norm = normalizePhoneNumber(raw)
        if (norm.isEmpty()) return emptyList()
        val keys = mutableListOf(norm)
        val digits = norm.filter { it in '0'..'9' }
        if (digits.length >= 11) {
            val tail11 = digits.takeLast(11)
            if (tail11 != norm) keys.add(tail11)
        }
        return keys
    }

    private fun matchesNumberList(rawCaller: String, list: List<String>): Boolean {
        if (list.isEmpty()) return false
        val callerKeys = phoneMatchKeys(rawCaller)
        if (callerKeys.isEmpty()) return false
        for (item in list) {
            val itemKeys = phoneMatchKeys(item)
            if (callerKeys.any { it in itemKeys }) return true
        }
        return false
    }

    private fun isAnonymousOrHiddenCaller(rawCaller: String): Boolean {
        val trimmed = rawCaller.trim()
        if (trimmed.isEmpty()) return true
        when (trimmed.lowercase()) {
            "unknown", "private", "restricted", "anonymous", "unavailable", "payphone",
            "未知", "未知号码", "私人号码", "-1", "-2" -> return true
        }
        return trimmed.none { it in '0'..'9' }
    }

    private fun isInternationalNonCNCaller(rawCaller: String): Boolean {
        val sb = StringBuilder()
        for ((idx, ch) in rawCaller.trim().withIndex()) {
            if (ch in '0'..'9') sb.append(ch)
            else if (ch == '+' && idx == 0) sb.append(ch)
        }
        val s = sb.toString()
        if (s.startsWith("+")) return !s.startsWith("+86")
        if (s.startsWith("00")) return !s.startsWith("0086")
        return false
    }

    internal fun isMarketingHotline(rawCaller: String): Boolean {
        val norm = normalizePhoneNumber(rawCaller).filter { it in '0'..'9' }
        if (norm.length < 7) return false
        val candidates = mutableListOf(norm)
        if (norm.startsWith("0") && norm.length >= 10) {
            if (norm.startsWith("010") || norm.startsWith("02")) {
                candidates.add(norm.substring(3))
            } else if (norm.length >= 11) {
                candidates.add(norm.substring(4))
            }
        }
        return candidates.any { c ->
            ((c.startsWith("400") || c.startsWith("800")) && c.length >= 10) ||
                (c.startsWith("1010") && c.length >= 8) ||
                (c.startsWith("95") && c.length >= 7 && !c.startsWith("955"))
        }
    }

    internal fun isVirtualOperatorNumber(rawCaller: String): Boolean {
        var norm = normalizePhoneNumber(rawCaller).filter { it in '0'..'9' }
        if (norm.length > 11) norm = norm.takeLast(11)
        if (norm.length != 11) return false
        return listOf("170", "171", "162", "165", "167").any { norm.startsWith(it) }
    }

    private fun matchBlockedPrefix(rawCaller: String, prefixes: List<String>): String? {
        if (prefixes.isEmpty()) return null
        val sb = StringBuilder()
        for ((idx, ch) in rawCaller.trim().withIndex()) {
            if (ch in '0'..'9') sb.append(ch)
            else if (ch == '+' && idx == 0) sb.append(ch)
        }
        val rawClean = sb.toString()
        val normClean = normalizePhoneNumber(rawCaller)
        for (prefRaw in prefixes) {
            val p = prefRaw.trim().removeSuffix("*").trim()
            if (p.isEmpty()) continue
            if ((rawClean.isNotEmpty() && rawClean.startsWith(p)) ||
                (normClean.isNotEmpty() && normClean.startsWith(p))
            ) {
                return p
            }
        }
        return null
    }

    internal fun isWithinQuietHours(minuteOfDay: Int, startMin: Int, endMin: Int): Boolean {
        if (startMin !in 0..1439 || endMin !in 0..1439 || startMin == endMin) return false
        return if (startMin < endMin) {
            minuteOfDay in startMin until endMin
        } else {
            minuteOfDay >= startMin || minuteOfDay < endMin
        }
    }

    private fun isLocalAndroidContact(context: Context?, rawCaller: String): Boolean {
        if (context == null || rawCaller.isBlank()) return false
        return runCatching {
            val uri = Uri.withAppendedPath(ContactsContract.PhoneLookup.CONTENT_FILTER_URI, Uri.encode(rawCaller))
            context.contentResolver.query(uri, arrayOf(ContactsContract.PhoneLookup._ID), null, null, null)?.use { c ->
                c.moveToFirst()
            } ?: false
        }.getOrDefault(false)
    }

    fun evaluatePure(
        policy: CallShieldPolicy?,
        slotIndex: Int,
        subId: Int,
        rawCaller: String,
        repeatedWithinWindow: Boolean,
        currentMinuteOfDay: Int,
        localContactMatched: Boolean = false
    ): ShieldDecision {
        if (policy == null || !policy.enabled) return ShieldDecision(false)
        val simRule = policy.simRulesList.firstOrNull { subId > 0 && it.subId > 0 && it.subId == subId }
            ?: policy.simRulesList.firstOrNull { it.slotIndex == slotIndex }
            ?: policy.simRulesList.firstOrNull()
            ?: defaultSimRule(slotIndex, subId)
        if (!simRule.enabled) return ShieldDecision(false)

        val anonymous = isAnonymousOrHiddenCaller(rawCaller)

        // 1. Whitelist always passes
        if (!anonymous && matchesNumberList(rawCaller, policy.whitelistNumbersList)) {
            return ShieldDecision(false)
        }

        // 2. Explicit Blacklist always blocks
        if (!anonymous && matchesNumberList(rawCaller, policy.blacklistNumbersList)) {
            return ShieldDecision(true, "BLACKLIST", "黑名单号码拦截")
        }

        // 3. Per-SIM Block-All Roaming / OTP-Only Card Protection
        if (simRule.blockAllIncoming) {
            return ShieldDecision(true, "BLOCK_ALL", "本卡开启全量来电拦截 (漫游防扣费/保号模式)")
        }

        // 4. Anonymous / Hidden Caller ID
        if (anonymous) {
            return if (simRule.blockAnonymous) {
                ShieldDecision(true, "ANONYMOUS", "隐藏或未知主叫号码拦截")
            } else {
                ShieldDecision(false)
            }
        }

        // Repeated-call 3-minute breakthrough for heuristic rules
        if (simRule.allowRepeatedCalls && repeatedWithinWindow) {
            return ShieldDecision(false)
        }

        // 5. International non-CN caller
        if (simRule.blockInternational && isInternationalNonCNCaller(rawCaller)) {
            return ShieldDecision(true, "INTERNATIONAL", "境外/国际长途来电拦截")
        }

        // 6. Custom Blocked Prefix
        matchBlockedPrefix(rawCaller, policy.blockedPrefixesList)?.let { p ->
            return ShieldDecision(true, "PREFIX:$p", "自定义号段前缀拦截 ($p*)")
        }

        // 7. Synced iPhone Contact Hashes or Local Android Contacts bypass heuristic spam filters
        val hashSet = policy.contactHashesList.map { it.lowercase() }.toHashSet()
        val knownContact = localContactMatched || contactNumberHashes(rawCaller).any { it in hashSet }

        if (!knownContact) {
            if (simRule.blockMarketing && isMarketingHotline(rawCaller)) {
                return ShieldDecision(true, "MARKETING_95_400", "营销/客服推销号段拦截 (95/400/1010)")
            }
            if (simRule.blockVirtualOperators && isVirtualOperatorNumber(rawCaller)) {
                return ShieldDecision(true, "VIRTUAL_CARRIER", "虚拟运营商高频骚扰号段拦截")
            }
            if (simRule.blockStrangers) {
                return ShieldDecision(true, "STRANGER", "陌生号码拦截 (仅放行白名单与通讯录)")
            }
        }

        // 8. Quiet Hours
        if (simRule.quietHoursEnabled &&
            isWithinQuietHours(currentMinuteOfDay, simRule.quietStartMinute, simRule.quietEndMinute)
        ) {
            return ShieldDecision(true, "QUIET_HOURS", "夜间免打扰时段自动拦截")
        }

        return ShieldDecision(false)
    }

    fun evaluateDetailedPure(
        policy: CallShieldPolicy?,
        slotIndex: Int,
        subId: Int,
        rawCaller: String,
        repeatedWithinWindow: Boolean,
        currentMinuteOfDay: Int,
        localContactMatched: Boolean = false
    ): LocalScreeningEvaluation {
        val localDec = evaluatePure(
            policy = policy,
            slotIndex = slotIndex,
            subId = subId,
            rawCaller = rawCaller,
            repeatedWithinWindow = repeatedWithinWindow,
            currentMinuteOfDay = currentMinuteOfDay,
            localContactMatched = localContactMatched
        )
        if (localDec.blocked || policy == null || !policy.enabled || !policy.cloudLookupEnabled) {
            return LocalScreeningEvaluation(localDec, eligibleForCloudLookup = false)
        }
        val simRule = policy.simRulesList.firstOrNull { subId > 0 && it.subId > 0 && it.subId == subId }
            ?: policy.simRulesList.firstOrNull { it.slotIndex == slotIndex }
            ?: policy.simRulesList.firstOrNull()
            ?: defaultSimRule(slotIndex, subId)
        if (!simRule.enabled || isAnonymousOrHiddenCaller(rawCaller)) {
            return LocalScreeningEvaluation(localDec, eligibleForCloudLookup = false)
        }
        if (matchesNumberList(rawCaller, policy.whitelistNumbersList)) {
            return LocalScreeningEvaluation(localDec, eligibleForCloudLookup = false)
        }
        if (simRule.allowRepeatedCalls && repeatedWithinWindow) {
            return LocalScreeningEvaluation(localDec, eligibleForCloudLookup = false)
        }
        val hashSet = policy.contactHashesList.map { it.lowercase() }.toHashSet()
        val knownContact = localContactMatched || contactNumberHashes(rawCaller).any { it in hashSet }
        if (knownContact) {
            return LocalScreeningEvaluation(localDec, eligibleForCloudLookup = false)
        }
        return LocalScreeningEvaluation(localDec, eligibleForCloudLookup = true)
    }

    fun evaluateIncomingCallDetailed(
        context: Context,
        slotIndex: Int,
        subId: Int,
        rawCaller: String,
        nowMs: Long = System.currentTimeMillis()
    ): LocalScreeningEvaluation {
        val policy = loadPolicy(context)
        val normCaller = normalizePhoneNumber(rawCaller)
        val attemptKey = "$slotIndex|$normCaller"

        recentCallAttempts.entries.removeIf { nowMs - it.value > REPEATED_CALL_WINDOW_MS }
        val prevTs = if (normCaller.isNotEmpty()) recentCallAttempts[attemptKey] else null
        val repeated = prevTs != null && (nowMs - prevTs in 1_500L..REPEATED_CALL_WINDOW_MS)
        if (normCaller.isNotEmpty()) {
            recentCallAttempts[attemptKey] = nowMs
        }

        val cal = Calendar.getInstance().apply { timeInMillis = nowMs }
        val curMin = cal.get(Calendar.HOUR_OF_DAY) * 60 + cal.get(Calendar.MINUTE)
        val localContact = isLocalAndroidContact(context, rawCaller)

        return evaluateDetailedPure(
            policy = policy,
            slotIndex = slotIndex,
            subId = subId,
            rawCaller = rawCaller,
            repeatedWithinWindow = repeated,
            currentMinuteOfDay = curMin,
            localContactMatched = localContact
        )
    }

    fun evaluateIncomingCall(
        context: Context,
        slotIndex: Int,
        subId: Int,
        rawCaller: String,
        nowMs: Long = System.currentTimeMillis()
    ): ShieldDecision =
        evaluateIncomingCallDetailed(context, slotIndex, subId, rawCaller, nowMs).decision

    fun markAndBuildInterceptEntry(
        slotIndex: Int,
        subId: Int,
        simLabel: String,
        rawCaller: String,
        rule: String,
        detail: String,
        nowMs: Long = System.currentTimeMillis()
    ): CallLogEntry {
        val norm = normalizePhoneNumber(rawCaller).ifEmpty { "anonymous" }
        recentlyIntercepted.entries.removeIf { nowMs - it.value > INTERCEPT_DEDUP_WINDOW_MS }
        recentlyIntercepted["$slotIndex|$norm"] = nowMs

        return CallLogEntry.newBuilder()
            .setCallId(UUID.randomUUID().toString())
            .setDirection("inbound")
            .setSubId(subId)
            .setSlotIndex(slotIndex)
            .setSimLabel(simLabel)
            .setRemoteNumber(rawCaller.ifBlank { "未知号码" })
            .setFinalState(CallState.CALL_STATE_ENDED)
            .setHangupReason(HangupReason.HANGUP_REASON_SPAM_INTERCEPTED)
            .setStartedAtMs(nowMs)
            .setEndedAtMs(nowMs)
            .setInterceptRule(rule)
            .setInterceptDetail(detail)
            .build()
    }

    fun wasRecentlyIntercepted(slotIndex: Int, rawCaller: String, nowMs: Long = System.currentTimeMillis()): Boolean {
        val norm = normalizePhoneNumber(rawCaller).ifEmpty { "anonymous" }
        val ts = recentlyIntercepted["$slotIndex|$norm"] ?: return false
        return (nowMs - ts) in -INTERCEPT_DEDUP_WINDOW_MS..INTERCEPT_DEDUP_WINDOW_MS
    }
}
