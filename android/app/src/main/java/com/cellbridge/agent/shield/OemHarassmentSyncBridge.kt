package com.cellbridge.agent.shield

import android.content.ContentResolver
import android.content.ContentValues
import android.content.Context
import android.database.ContentObserver
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.BlockedNumberContract
import android.provider.Settings
import android.util.Log
import com.cellbridge.agent.hardware.DeviceProfile
import com.cellbridge.agent.proto.v1.CallShieldPolicy
import com.cellbridge.agent.proto.v1.ShieldIntelEntry
import com.cellbridge.agent.proto.v1.SimShieldRule
import com.cellbridge.agent.service.BridgeForegroundService
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * Snapshot of harassment interception rules & number lists read from ColorOS (`com.oplus.blacklistapp`)
 * and/or AOSP `BlockedNumberContract`.
 */
data class OemHarassmentSnapshot(
    val colorOsAvailable: Boolean,
    val aospBlockedQuerySucceeded: Boolean = true,
    val colorOsListQuerySucceeded: Boolean,
    val slot0BlockAll: Boolean,
    val slot1BlockAll: Boolean,
    val slot0BlockStrangers: Boolean,
    val slot1BlockStrangers: Boolean,
    val slot0BlockAnonymous: Boolean,
    val slot1BlockAnonymous: Boolean,
    val slot0BlockMarkedSpam: Boolean,
    val slot1BlockMarkedSpam: Boolean,
    val slot0AllowRepeated: Boolean,
    val slot1AllowRepeated: Boolean,
    val slot0QuietHoursEnabled: Boolean,
    val slot1QuietHoursEnabled: Boolean,
    val slot0QuietStartMin: Int,
    val slot0QuietEndMin: Int,
    val slot1QuietStartMin: Int,
    val slot1QuietEndMin: Int,
    val blacklistNumbers: List<String>,
    val romUpdateBlacklistNumbers: List<String>,
    val whitelistNumbers: List<String>,
    val blockedPrefixes: List<String>
)

/**
 * Continuous Bidirectional Sync Bridge between CellBridge's cross-ROM [CallShieldEngine] and:
 * 1. ColorOS / OxygenOS / RealmeUI System Harassment Filter (`com.oplus.blacklistapp`:
 *    `Settings.Global` `oplus_customize_harass_intercept_*` + `content://com.oplus.provider.BlackListProvider`
 *    `bl_list` [list_type 1=blacklist, 2=whitelist, 3=prefix], `romupdate_bl_list`, `sn_list`).
 * 2. Universal AOSP `BlockedNumberContract` (`content://com.android.blockednumber/blocked`) across all ROMs.
 *
 * Guarantees:
 * - On non-ColorOS devices (Pixel, Samsung, Xiaomi, vivo, LineageOS), [CallShieldEngine] operates 100%
 *   standalone via AOSP `ROLE_CALL_SCREENING` + `BlockedNumberContract` with zero ColorOS dependency.
 * - On ColorOS devices, existing and future ColorOS rules, user blacklists/whitelists/prefixes, and
 *   future ColorOS ROM/cloud-pushed `romupdate_bl_list` updates are automatically pulled and synced in
 *   real time to Go Server & iPhone, while iPhone edits write back cleanly into ColorOS without loops.
 */
class OemHarassmentSyncBridge(
    private val context: Context,
    private val onPolicyPulledFromOem: (CallShieldPolicy) -> Unit
) {

    private val syncExecutor: ScheduledExecutorService = Executors.newSingleThreadScheduledExecutor { r ->
        Thread(r, "CellBridge-OemShieldSync").apply { isDaemon = true }
    }
    private val mainHandler = Handler(Looper.getMainLooper())
    private val started = AtomicBoolean(false)
    private val suppressObserverUntilMs = AtomicLong(0L)
    @Volatile
    private var pendingDebounceTask: ScheduledFuture<*>? = null
    @Volatile
    private var periodicTask: ScheduledFuture<*>? = null

    private val contentObserver = object : ContentObserver(mainHandler) {
        override fun onChange(selfChange: Boolean, uri: Uri?) {
            super.onChange(selfChange, uri)
            if (System.currentTimeMillis() < suppressObserverUntilMs.get()) {
                return
            }
            scheduleDebouncedPull("observer:${uri?.lastPathSegment ?: "change"}")
        }
    }

    fun start() {
        if (!started.compareAndSet(false, true)) return
        registerObservers()
        // Immediate initial pull from ColorOS / AOSP on startup
        syncExecutor.execute {
            runCatching { pullFromOemIfChanged("startup") }
                .onFailure { Log.w(TAG, "Initial OEM harassment pull warning: ${it.message}") }
        }
        // Periodic 5-minute reconciliation catches silent ColorOS cloud/OTA `romupdate_bl_list` updates
        periodicTask = syncExecutor.scheduleWithFixedDelay(
            {
                if (System.currentTimeMillis() >= suppressObserverUntilMs.get()) {
                    runCatching { pullFromOemIfChanged("periodic") }
                }
            },
            5L,
            5L,
            TimeUnit.MINUTES
        )
    }

    fun stop() {
        if (!started.compareAndSet(true, false)) return
        runCatching { context.contentResolver.unregisterContentObserver(contentObserver) }
        pendingDebounceTask?.cancel(false)
        periodicTask?.cancel(false)
        runCatching { syncExecutor.shutdownNow() }
    }

    fun suppressSelfEcho(durationMs: Long = 2_500L) {
        suppressObserverUntilMs.set(System.currentTimeMillis() + durationMs)
    }

    private fun scheduleDebouncedPull(reason: String) {
        if (!started.get()) return
        pendingDebounceTask?.cancel(false)
        pendingDebounceTask = syncExecutor.schedule(
            {
                if (System.currentTimeMillis() >= suppressObserverUntilMs.get()) {
                    runCatching { pullFromOemIfChanged(reason) }
                        .onFailure { Log.w(TAG, "OEM harassment pull error ($reason): ${it.message}") }
                }
            },
            350L,
            TimeUnit.MILLISECONDS
        )
    }

    private fun registerObservers() {
        val cr = context.contentResolver
        if (isColorOsHarassmentAvailable(context)) {
            for (key in WATCHED_COLOROS_GLOBAL_KEYS) {
                runCatching {
                    cr.registerContentObserver(Settings.Global.getUriFor(key), false, contentObserver)
                }
            }
            for (auth in COLOROS_PROVIDER_AUTHORITIES) {
                runCatching {
                    cr.registerContentObserver(Uri.parse("content://$auth"), true, contentObserver)
                }
            }
            Log.i(TAG, "Registered live ContentObservers on ColorOS BlackListProvider & Settings.Global")
        }
        runCatching {
            cr.registerContentObserver(BlockedNumberContract.BlockedNumbers.CONTENT_URI, true, contentObserver)
        }
    }

    private fun pullFromOemIfChanged(reason: String) {
        val snap = readOemSnapshot(context) ?: return
        val current = CallShieldEngine.loadPolicy(context)
        val prevSnap = loadLastOemSnapshot(context)
        val merged = applyOemDeltaToPolicy(current, prevSnap, snap)
        saveLastOemSnapshot(context, snap)

        // Deposit any newly discovered ColorOS RUS cloud blacklist numbers (`romupdate_bl_list`)
        // into CellBridge Server's federated spam intelligence DB for non-ColorOS gateways!
        if (current.federatedLearningEnabled && snap.romUpdateBlacklistNumbers.isNotEmpty()) {
            val prevRomSet = prevSnap?.romUpdateBlacklistNumbers
                ?.map { CallShieldEngine.normalizePhoneNumber(it) }
                ?.toSet() ?: emptySet()
            val newRomEntries = snap.romUpdateBlacklistNumbers
                .filter { CallShieldEngine.normalizePhoneNumber(it) !in prevRomSet }
                .map { num ->
                    ShieldIntelEntry.newBuilder()
                        .setPattern(num)
                        .setIsPrefix(false)
                        .setCategory("ROM_CLOUD_BLACKLIST")
                        .setLabel("ColorOS RUS 云控诈骗黑名单同步")
                        .setSourceDevice(DeviceProfile.defaultDeviceId())
                        .build()
                }
            if (newRomEntries.isNotEmpty()) {
                BridgeForegroundService.reportFederatedOemSpamEntries(newRomEntries)
            }
        }
        if (policySemanticSignature(merged) == policySemanticSignature(current)) {
            return
        }
        val stamped = merged.toBuilder()
            .setUpdatedAtMs(System.currentTimeMillis())
            .build()
        Log.i(
            TAG,
            "Pulled updated harassment rules from OEM ($reason): enabled=${stamped.enabled}, " +
                "bl=${stamped.blacklistNumbersCount}, wl=${stamped.whitelistNumbersCount}, pref=${stamped.blockedPrefixesCount}"
        )
        CallShieldEngine.updateLocalCachedPolicyFromOem(context, stamped)
        onPolicyPulledFromOem(stamped)
    }

    companion object {
        private const val TAG = "OemHarassmentSync"
        private const val SYNC_PREFS_NAME = "cellbridge_oem_harassment_sync"
        private const val KEY_LAST_SNAPSHOT_JSON = "last_oem_snapshot_json"

        @Volatile
        private var cachedRootCheckAtMs: Long = 0L
        @Volatile
        private var cachedRootAvailable: Boolean = false

        private const val COLOROS_LIST_TYPE_BLACK = 1
        private const val COLOROS_LIST_TYPE_WHITE = 2
        private const val COLOROS_LIST_TYPE_PREFIX = 3
        private const val COLOROS_BLOCK_TYPE_CALL_AND_SMS = 3

        private val COLOROS_PROVIDER_AUTHORITIES = listOf(
            "com.oplus.provider.BlackListProvider",
            "com.coloros.provider.BlackListProvider"
        )

        private val WATCHED_COLOROS_GLOBAL_KEYS = listOf(
            "oplus_customize_sim2_use_sim1_rules",
            "oplus_customize_harass_intercept_all_incoming_calls",
            "oplus_customize_harass_intercept_all_strangers_calls",
            "oplus_customize_harass_intercept_unknown",
            "oplus_customize_harass_intercept_mark_number_enbale",
            "oplus_customize_harass_intercept_marked_number_v2_slot_0",
            "oplus_customize_harass_intercept_marked_number_v2_slot_1",
            "oplus_customize_harass_intercept_mark_number_fraud_v2",
            "oplus_customize_harass_intercept_mark_number_harassment_v2",
            "oplus_customize_harass_intercept_mark_number_advertising_v2",
            "oplus_customize_harass_intercept_mark_number_intermediary_v2",
            "oplus_customize_not_intercept_repeat_call",
            "oplus_customize_auto_open_and_close_all_strangers",
            "oplus_customize_open_start_hour_all_strangers_0",
            "oplus_customize_open_start_minute_all_strangers_0",
            "oplus_customize_open_end_hour_all_strangers_0",
            "oplus_customize_open_end_minute_all_strangers_0",
            "oplus_customize_open_start_hour_all_strangers_1",
            "oplus_customize_open_start_minute_all_strangers_1",
            "oplus_customize_open_end_hour_all_strangers_1",
            "oplus_customize_open_end_minute_all_strangers_1"
        )

        fun isColorOsHarassmentAvailable(context: Context): Boolean {
            val pm = context.packageManager
            for (auth in COLOROS_PROVIDER_AUTHORITIES) {
                if (runCatching { pm.resolveContentProvider(auth, 0) != null }.getOrDefault(false)) {
                    return true
                }
            }
            return runCatching {
                pm.getPackageInfo("com.oplus.blacklistapp", 0)
                true
            }.getOrDefault(false)
        }

        private fun resolveColorOsAuthority(context: Context): String? {
            val pm = context.packageManager
            return COLOROS_PROVIDER_AUTHORITIES.firstOrNull { auth ->
                runCatching { pm.resolveContentProvider(auth, 0) != null }.getOrDefault(false)
            }
        }

        internal fun evalDualSimBit(mask: Int, slotIndex: Int, sim2UsesSim1: Boolean): Boolean {
            val effectiveSlot = if (slotIndex == 1 && sim2UsesSim1) 0 else slotIndex
            val bit = if (effectiveSlot == 0) 1 else 2
            return (mask and bit) == bit
        }

        internal fun encodeDualSimMask(slot0: Boolean, slot1: Boolean): Int {
            var mask = 0
            if (slot0) mask = mask or 1
            if (slot1) mask = mask or 2
            return mask
        }

        /**
         * Reads live ColorOS `Settings.Global` + `BlackListProvider` (`bl_list`, `romupdate_bl_list`, `sn_list`)
         * and standard AOSP `BlockedNumberContract` into a canonical [OemHarassmentSnapshot].
         */
        fun readOemSnapshot(context: Context): OemHarassmentSnapshot? {
            val cr = context.contentResolver
            val colorOsAuth = resolveColorOsAuthority(context)
            val hasColorOs = colorOsAuth != null

            val (aospOk, aospBlocked) = queryAospBlockedNumbers(cr)
            if (!hasColorOs) {
                if (!aospOk && aospBlocked.isEmpty()) return null
                return OemHarassmentSnapshot(
                    colorOsAvailable = false,
                    aospBlockedQuerySucceeded = aospOk,
                    colorOsListQuerySucceeded = false,
                    slot0BlockAll = false,
                    slot1BlockAll = false,
                    slot0BlockStrangers = false,
                    slot1BlockStrangers = false,
                    slot0BlockAnonymous = true,
                    slot1BlockAnonymous = true,
                    slot0BlockMarkedSpam = true,
                    slot1BlockMarkedSpam = true,
                    slot0AllowRepeated = true,
                    slot1AllowRepeated = true,
                    slot0QuietHoursEnabled = false,
                    slot1QuietHoursEnabled = false,
                    slot0QuietStartMin = 23 * 60,
                    slot0QuietEndMin = 8 * 60,
                    slot1QuietStartMin = 23 * 60,
                    slot1QuietEndMin = 8 * 60,
                    blacklistNumbers = aospBlocked,
                    romUpdateBlacklistNumbers = emptyList(),
                    whitelistNumbers = emptyList(),
                    blockedPrefixes = emptyList()
                )
            }

            fun getGlobalInt(key: String, def: Int = 0): Int =
                runCatching { Settings.Global.getInt(cr, key, def) }.getOrDefault(def)

            val shareMask = getGlobalInt("oplus_customize_sim2_use_sim1_rules", 3)
            val sim2UsesSim1 = (shareMask and 2) == 2

            val blockAllMask = getGlobalInt("oplus_customize_harass_intercept_all_incoming_calls", 0)
            val strangersMask = getGlobalInt("oplus_customize_harass_intercept_all_strangers_calls", 0)
            val unknownMask = getGlobalInt("oplus_customize_harass_intercept_unknown", 0)
            val repeatAllowMask = getGlobalInt("oplus_customize_not_intercept_repeat_call", 3)
            val quietMask = getGlobalInt("oplus_customize_auto_open_and_close_all_strangers", 0)

            val markEnableMask = getGlobalInt("oplus_customize_harass_intercept_mark_number_enbale", 3)
            val markSlot0 = getGlobalInt("oplus_customize_harass_intercept_marked_number_v2_slot_0", 1) != 0 ||
                evalDualSimBit(markEnableMask, 0, false)
            val markSlot1Raw = getGlobalInt("oplus_customize_harass_intercept_marked_number_v2_slot_1", 1) != 0 ||
                evalDualSimBit(markEnableMask, 1, sim2UsesSim1)
            val markSlot1 = if (sim2UsesSim1) markSlot0 else markSlot1Raw

            val qStart0 = (getGlobalInt("oplus_customize_open_start_hour_all_strangers_0", 23).coerceIn(0, 23) * 60) +
                getGlobalInt("oplus_customize_open_start_minute_all_strangers_0", 0).coerceIn(0, 59)
            val qEnd0 = (getGlobalInt("oplus_customize_open_end_hour_all_strangers_0", 8).coerceIn(0, 23) * 60) +
                getGlobalInt("oplus_customize_open_end_minute_all_strangers_0", 0).coerceIn(0, 59)
            val qStart1 = if (sim2UsesSim1) qStart0 else {
                (getGlobalInt("oplus_customize_open_start_hour_all_strangers_1", 23).coerceIn(0, 23) * 60) +
                    getGlobalInt("oplus_customize_open_start_minute_all_strangers_1", 0).coerceIn(0, 59)
            }
            val qEnd1 = if (sim2UsesSim1) qEnd0 else {
                (getGlobalInt("oplus_customize_open_end_hour_all_strangers_1", 8).coerceIn(0, 23) * 60) +
                    getGlobalInt("oplus_customize_open_end_minute_all_strangers_1", 0).coerceIn(0, 59)
            }

            val blacklist = LinkedHashSet<String>(aospBlocked)
            val whitelist = LinkedHashSet<String>()
            val prefixes = LinkedHashSet<String>()
            val romBlacklist = LinkedHashSet<String>()

            var blQueryOk = false
            // 1. User blacklist / whitelist / prefix list from ColorOS `bl_list`
            runCatching {
                cr.query(
                    Uri.parse("content://$colorOsAuth/bl_list"),
                    arrayOf("number", "list_type"),
                    null,
                    null,
                    null
                )?.use { c ->
                    blQueryOk = true
                    val numIdx = c.getColumnIndex("number")
                    val typeIdx = c.getColumnIndex("list_type")
                    while (c.moveToNext()) {
                        val num = if (numIdx >= 0) c.getString(numIdx)?.trim().orEmpty() else ""
                        if (num.isEmpty()) continue
                        when (if (typeIdx >= 0) c.getInt(typeIdx) else COLOROS_LIST_TYPE_BLACK) {
                            COLOROS_LIST_TYPE_WHITE -> whitelist.add(num)
                            COLOROS_LIST_TYPE_PREFIX -> prefixes.add(num.removeSuffix("*"))
                            else -> blacklist.add(num)
                        }
                    }
                }
            }.onFailure {
                Log.w(TAG, "Direct ColorOS bl_list query denied (${it.message}); trying root content fallback if granted")
                if (queryColorOsListsViaRoot(colorOsAuth, blacklist, whitelist, prefixes, romBlacklist)) {
                    blQueryOk = true
                }
            }

            if (blQueryOk) {
                // 2. ColorOS cloud / ROM-updated spam blacklist (`romupdate_bl_list`)
                runCatching {
                    cr.query(
                        Uri.parse("content://$colorOsAuth/romupdate_bl_list"),
                        arrayOf("number", "list_type"),
                        null,
                        null,
                        null
                    )?.use { c ->
                        val numIdx = c.getColumnIndex("number")
                        val typeIdx = c.getColumnIndex("list_type")
                        while (c.moveToNext()) {
                            val num = if (numIdx >= 0) c.getString(numIdx)?.trim().orEmpty() else ""
                            if (num.isEmpty()) continue
                            val lt = if (typeIdx >= 0) c.getInt(typeIdx) else COLOROS_LIST_TYPE_BLACK
                            if (lt == COLOROS_LIST_TYPE_WHITE) {
                                whitelist.add(num)
                            } else {
                                romBlacklist.add(num)
                            }
                        }
                    }
                }

                // 3. ColorOS `sn_list` special prefix numbers
                runCatching {
                    cr.query(
                        Uri.parse("content://$colorOsAuth/sn_list"),
                        arrayOf("SpecialName"),
                        null,
                        null,
                        null
                    )?.use { c ->
                        val snIdx = c.getColumnIndex("SpecialName")
                        while (c.moveToNext()) {
                            val sn = if (snIdx >= 0) c.getString(snIdx)?.trim().orEmpty() else ""
                            val cleanPref = sn.removeSuffix("*").filter { it.isDigit() || it == '+' }
                            if (cleanPref.isNotEmpty()) {
                                prefixes.add(cleanPref)
                            }
                        }
                    }
                }
            }

            return OemHarassmentSnapshot(
                colorOsAvailable = true,
                aospBlockedQuerySucceeded = aospOk,
                colorOsListQuerySucceeded = blQueryOk,
                slot0BlockAll = evalDualSimBit(blockAllMask, 0, sim2UsesSim1),
                slot1BlockAll = evalDualSimBit(blockAllMask, 1, sim2UsesSim1),
                slot0BlockStrangers = evalDualSimBit(strangersMask, 0, sim2UsesSim1),
                slot1BlockStrangers = evalDualSimBit(strangersMask, 1, sim2UsesSim1),
                slot0BlockAnonymous = evalDualSimBit(unknownMask, 0, sim2UsesSim1),
                slot1BlockAnonymous = evalDualSimBit(unknownMask, 1, sim2UsesSim1),
                slot0BlockMarkedSpam = markSlot0,
                slot1BlockMarkedSpam = markSlot1,
                slot0AllowRepeated = evalDualSimBit(repeatAllowMask, 0, sim2UsesSim1),
                slot1AllowRepeated = evalDualSimBit(repeatAllowMask, 1, sim2UsesSim1),
                slot0QuietHoursEnabled = evalDualSimBit(quietMask, 0, sim2UsesSim1),
                slot1QuietHoursEnabled = evalDualSimBit(quietMask, 1, sim2UsesSim1),
                slot0QuietStartMin = qStart0,
                slot0QuietEndMin = qEnd0,
                slot1QuietStartMin = qStart1,
                slot1QuietEndMin = qEnd1,
                blacklistNumbers = blacklist.toList(),
                romUpdateBlacklistNumbers = romBlacklist.toList(),
                whitelistNumbers = whitelist.toList(),
                blockedPrefixes = prefixes.toList()
            )
        }

        private fun queryAospBlockedNumbers(cr: ContentResolver): Pair<Boolean, List<String>> {
            val out = LinkedHashSet<String>()
            var ok = false
            runCatching {
                cr.query(
                    BlockedNumberContract.BlockedNumbers.CONTENT_URI,
                    arrayOf(BlockedNumberContract.BlockedNumbers.COLUMN_ORIGINAL_NUMBER),
                    null,
                    null,
                    null
                )?.use { c ->
                    ok = true
                    val idx = c.getColumnIndex(BlockedNumberContract.BlockedNumbers.COLUMN_ORIGINAL_NUMBER)
                    while (c.moveToNext()) {
                        val num = if (idx >= 0) c.getString(idx)?.trim().orEmpty() else ""
                        if (num.isNotEmpty()) out.add(num)
                    }
                }
            }
            return ok to out.toList()
        }

        private fun isRootShellAvailable(): Boolean {
            val now = System.currentTimeMillis()
            if (now - cachedRootCheckAtMs < 60_000L) {
                return cachedRootAvailable
            }
            val ok = runCatching {
                val p = ProcessBuilder("su", "-c", "id -u").redirectErrorStream(true).start()
                val done = p.waitFor(1500L, TimeUnit.MILLISECONDS)
                val out = if (done) p.inputStream.bufferedReader().readText().trim() else ""
                done && p.exitValue() == 0 && out == "0"
            }.getOrDefault(false)
            cachedRootAvailable = ok
            cachedRootCheckAtMs = now
            return ok
        }

        private fun queryColorOsListsViaRoot(
            authority: String,
            blacklist: MutableSet<String>,
            whitelist: MutableSet<String>,
            prefixes: MutableSet<String>,
            romBlacklist: MutableSet<String>
        ): Boolean {
            if (!isRootShellAvailable()) return false
            return runCatching {
                val cmd = "content query --uri content://$authority/bl_list --projection number:list_type 2>/dev/null; " +
                    "echo '---ROM---'; " +
                    "content query --uri content://$authority/romupdate_bl_list --projection number:list_type 2>/dev/null"
                val proc = ProcessBuilder("su", "-c", cmd).redirectErrorStream(true).start()
                if (!proc.waitFor(3, TimeUnit.SECONDS) || proc.exitValue() != 0) return false
                val text = proc.inputStream.bufferedReader().readText()
                var inRom = false
                val numRegex = Regex("""number=([^,\r\n]+)""")
                val typeRegex = Regex("""list_type=(\d+)""")
                for (line in text.lineSequence()) {
                    if (line.trim() == "---ROM---") {
                        inRom = true
                        continue
                    }
                    if (!line.startsWith("Row:")) continue
                    val num = numRegex.find(line)?.groupValues?.get(1)?.trim().orEmpty()
                    if (num.isEmpty() || num == "NULL") continue
                    val lt = typeRegex.find(line)?.groupValues?.get(1)?.toIntOrNull() ?: COLOROS_LIST_TYPE_BLACK
                    if (inRom) {
                        if (lt == COLOROS_LIST_TYPE_WHITE) whitelist.add(num) else romBlacklist.add(num)
                    } else {
                        when (lt) {
                            COLOROS_LIST_TYPE_WHITE -> whitelist.add(num)
                            COLOROS_LIST_TYPE_PREFIX -> prefixes.add(num.removeSuffix("*"))
                            else -> blacklist.add(num)
                        }
                    }
                }
                true
            }.getOrDefault(false)
        }

        /**
         * 3-Way Delta Sync: applies ONLY the fields & list entries that actually changed in ColorOS / AOSP
         * between [prev] and [curr] onto CellBridge's [base] policy, preventing data loss when certain
         * OEM tables (e.g. `bl_list` whitelist without `OPLUS_COMPONENT_SAFE`) are non-readable while still
         * reflecting live additions AND deletions on all readable channels (`Settings.Global` + `BlockedNumberContract` + `bl_list`).
         */
        internal fun applyOemDeltaToPolicy(
            base: CallShieldPolicy,
            prev: OemHarassmentSnapshot?,
            curr: OemHarassmentSnapshot
        ): CallShieldPolicy {
            if (prev == null) {
                return mergeOemSnapshotIntoPolicy(base, curr, unionWithExistingBase = base.updatedAtMs > 0L)
            }
            val cleanBase = CallShieldEngine.sanitizePolicy(base)
            val baseRule0 = cleanBase.simRulesList.firstOrNull { it.slotIndex == 0 } ?: CallShieldEngine.defaultSimRule(0)
            val baseRule1 = cleanBase.simRulesList.firstOrNull { it.slotIndex == 1 } ?: CallShieldEngine.defaultSimRule(1)

            val r0Builder = baseRule0.toBuilder().setSlotIndex(0)
            val r1Builder = baseRule1.toBuilder().setSlotIndex(1)
            var newlyActivatedInOem = false

            if (curr.colorOsAvailable && prev.colorOsAvailable) {
                if (curr.slot0BlockAll != prev.slot0BlockAll) {
                    r0Builder.setBlockAllIncoming(curr.slot0BlockAll)
                    if (curr.slot0BlockAll) newlyActivatedInOem = true
                }
                if (curr.slot1BlockAll != prev.slot1BlockAll) {
                    r1Builder.setBlockAllIncoming(curr.slot1BlockAll)
                    if (curr.slot1BlockAll) newlyActivatedInOem = true
                }
                if (curr.slot0BlockStrangers != prev.slot0BlockStrangers) {
                    r0Builder.setBlockStrangers(curr.slot0BlockStrangers)
                    if (curr.slot0BlockStrangers) newlyActivatedInOem = true
                }
                if (curr.slot1BlockStrangers != prev.slot1BlockStrangers) {
                    r1Builder.setBlockStrangers(curr.slot1BlockStrangers)
                    if (curr.slot1BlockStrangers) newlyActivatedInOem = true
                }
                if (curr.slot0BlockAnonymous != prev.slot0BlockAnonymous) {
                    r0Builder.setBlockAnonymous(curr.slot0BlockAnonymous)
                }
                if (curr.slot1BlockAnonymous != prev.slot1BlockAnonymous) {
                    r1Builder.setBlockAnonymous(curr.slot1BlockAnonymous)
                }
                if (curr.slot0BlockMarkedSpam != prev.slot0BlockMarkedSpam) {
                    r0Builder.setBlockMarketing(curr.slot0BlockMarkedSpam)
                    r0Builder.setBlockVirtualOperators(curr.slot0BlockMarkedSpam)
                    if (curr.slot0BlockMarkedSpam) newlyActivatedInOem = true
                }
                if (curr.slot1BlockMarkedSpam != prev.slot1BlockMarkedSpam) {
                    r1Builder.setBlockMarketing(curr.slot1BlockMarkedSpam)
                    r1Builder.setBlockVirtualOperators(curr.slot1BlockMarkedSpam)
                    if (curr.slot1BlockMarkedSpam) newlyActivatedInOem = true
                }
                if (curr.slot0AllowRepeated != prev.slot0AllowRepeated) {
                    r0Builder.setAllowRepeatedCalls(curr.slot0AllowRepeated)
                }
                if (curr.slot1AllowRepeated != prev.slot1AllowRepeated) {
                    r1Builder.setAllowRepeatedCalls(curr.slot1AllowRepeated)
                }
                if (curr.slot0QuietHoursEnabled != prev.slot0QuietHoursEnabled) {
                    r0Builder.setQuietHoursEnabled(curr.slot0QuietHoursEnabled)
                    if (curr.slot0QuietHoursEnabled) newlyActivatedInOem = true
                }
                if (curr.slot1QuietHoursEnabled != prev.slot1QuietHoursEnabled) {
                    r1Builder.setQuietHoursEnabled(curr.slot1QuietHoursEnabled)
                    if (curr.slot1QuietHoursEnabled) newlyActivatedInOem = true
                }
                if (curr.slot0QuietStartMin != prev.slot0QuietStartMin) {
                    r0Builder.setQuietStartMinute(curr.slot0QuietStartMin)
                }
                if (curr.slot0QuietEndMin != prev.slot0QuietEndMin) {
                    r0Builder.setQuietEndMinute(curr.slot0QuietEndMin)
                }
                if (curr.slot1QuietStartMin != prev.slot1QuietStartMin) {
                    r1Builder.setQuietStartMinute(curr.slot1QuietStartMin)
                }
                if (curr.slot1QuietEndMin != prev.slot1QuietEndMin) {
                    r1Builder.setQuietEndMinute(curr.slot1QuietEndMin)
                }
            }

            val updatedBlacklist = if (curr.aospBlockedQuerySucceeded || curr.colorOsListQuerySucceeded) {
                val prevBl = mergeUniquePhoneLists(prev.blacklistNumbers, prev.romUpdateBlacklistNumbers)
                val currBl = mergeUniquePhoneLists(curr.blacklistNumbers, curr.romUpdateBlacklistNumbers)
                applyPhoneListDelta(cleanBase.blacklistNumbersList, prevBl, currBl, isPrefix = false)
            } else {
                cleanBase.blacklistNumbersList
            }

            val updatedWhitelist = if (curr.colorOsListQuerySucceeded && prev.colorOsListQuerySucceeded) {
                applyPhoneListDelta(cleanBase.whitelistNumbersList, prev.whitelistNumbers, curr.whitelistNumbers, isPrefix = false)
            } else if (curr.colorOsListQuerySucceeded) {
                mergeUniquePhoneLists(cleanBase.whitelistNumbersList, curr.whitelistNumbers)
            } else {
                cleanBase.whitelistNumbersList
            }

            val updatedPrefixes = if (curr.colorOsListQuerySucceeded && prev.colorOsListQuerySucceeded) {
                applyPhoneListDelta(cleanBase.blockedPrefixesList, prev.blockedPrefixes, curr.blockedPrefixes, isPrefix = true)
            } else if (curr.colorOsListQuerySucceeded) {
                applyPhoneListDelta(cleanBase.blockedPrefixesList, emptyList(), curr.blockedPrefixes, isPrefix = true)
            } else {
                cleanBase.blockedPrefixesList
            }

            return CallShieldEngine.sanitizePolicy(
                cleanBase.toBuilder()
                    .setEnabled(cleanBase.enabled || newlyActivatedInOem)
                    .clearSimRules()
                    .addSimRules(r0Builder.build())
                    .addSimRules(r1Builder.build())
                    .clearBlacklistNumbers()
                    .addAllBlacklistNumbers(updatedBlacklist)
                    .clearWhitelistNumbers()
                    .addAllWhitelistNumbers(updatedWhitelist)
                    .clearBlockedPrefixes()
                    .addAllBlockedPrefixes(updatedPrefixes)
                    .build()
            )
        }

        private fun applyPhoneListDelta(
            baseList: List<String>,
            prevOemList: List<String>,
            currOemList: List<String>,
            isPrefix: Boolean
        ): List<String> {
            fun normKey(raw: String): String {
                val t = raw.trim()
                return if (isPrefix) t.removeSuffix("*") else CallShieldEngine.normalizePhoneNumber(t).ifEmpty { t }
            }
            val prevKeys = prevOemList.map(::normKey).filter { it.isNotEmpty() }.toSet()
            val currKeys = currOemList.map(::normKey).filter { it.isNotEmpty() }.toSet()
            val removedKeys = prevKeys - currKeys
            val addedItems = currOemList.filter { val k = normKey(it); k.isNotEmpty() && k !in prevKeys }

            val retained = baseList.filter { normKey(it) !in removedKeys }
            return if (isPrefix) {
                (retained + addedItems).map { it.trim().removeSuffix("*") }.filter { it.isNotEmpty() }.distinct()
            } else {
                mergeUniquePhoneLists(retained, addedItems)
            }
        }

        /**
         * Merges an [OemHarassmentSnapshot] into CellBridge's [CallShieldPolicy]:
         * - On ColorOS, reflects ColorOS's live per-SIM switches & `bl_list` + `romupdate_bl_list` while
         *   preserving CellBridge-exclusive capabilities (`blockInternational`, `contactHashes` from iPhone).
         * - On AOSP, merges `BlockedNumberContract` entries into `blacklistNumbers`.
         */
        internal fun mergeOemSnapshotIntoPolicy(
            base: CallShieldPolicy,
            snap: OemHarassmentSnapshot,
            unionWithExistingBase: Boolean = false
        ): CallShieldPolicy {
            val cleanBase = CallShieldEngine.sanitizePolicy(base)
            if (!snap.colorOsAvailable) {
                val mergedBl = mergeUniquePhoneLists(cleanBase.blacklistNumbersList, snap.blacklistNumbers)
                return cleanBase.toBuilder()
                    .clearBlacklistNumbers()
                    .addAllBlacklistNumbers(mergedBl)
                    .build()
            }

            val baseRule0 = cleanBase.simRulesList.firstOrNull { it.slotIndex == 0 } ?: CallShieldEngine.defaultSimRule(0)
            val baseRule1 = cleanBase.simRulesList.firstOrNull { it.slotIndex == 1 } ?: CallShieldEngine.defaultSimRule(1)

            val rule0 = baseRule0.toBuilder()
                .setSlotIndex(0)
                .setBlockAllIncoming(snap.slot0BlockAll)
                .setBlockStrangers(snap.slot0BlockStrangers)
                .setBlockAnonymous(snap.slot0BlockAnonymous || baseRule0.blockAnonymous)
                .setBlockMarketing(snap.slot0BlockMarkedSpam)
                .setBlockVirtualOperators(snap.slot0BlockMarkedSpam)
                .setAllowRepeatedCalls(snap.slot0AllowRepeated)
                .setQuietHoursEnabled(snap.slot0QuietHoursEnabled)
                .setQuietStartMinute(snap.slot0QuietStartMin)
                .setQuietEndMinute(snap.slot0QuietEndMin)
                .build()

            val rule1 = baseRule1.toBuilder()
                .setSlotIndex(1)
                .setBlockAllIncoming(snap.slot1BlockAll)
                .setBlockStrangers(snap.slot1BlockStrangers)
                .setBlockAnonymous(snap.slot1BlockAnonymous || baseRule1.blockAnonymous)
                .setBlockMarketing(snap.slot1BlockMarkedSpam)
                .setBlockVirtualOperators(snap.slot1BlockMarkedSpam)
                .setAllowRepeatedCalls(snap.slot1AllowRepeated)
                .setQuietHoursEnabled(snap.slot1QuietHoursEnabled)
                .setQuietStartMinute(snap.slot1QuietStartMin)
                .setQuietEndMinute(snap.slot1QuietEndMin)
                .build()

            val oemBlacklist = mergeUniquePhoneLists(snap.blacklistNumbers, snap.romUpdateBlacklistNumbers)
            val finalBlacklist = if (!unionWithExistingBase && (snap.colorOsListQuerySucceeded || snap.aospBlockedQuerySucceeded)) {
                oemBlacklist
            } else {
                mergeUniquePhoneLists(cleanBase.blacklistNumbersList, oemBlacklist)
            }
            val finalWhitelist = if (!unionWithExistingBase && snap.colorOsListQuerySucceeded) {
                snap.whitelistNumbers
            } else {
                mergeUniquePhoneLists(cleanBase.whitelistNumbersList, snap.whitelistNumbers)
            }
            val finalPrefixes = if (!unionWithExistingBase && snap.colorOsListQuerySucceeded) {
                snap.blockedPrefixes
            } else {
                (cleanBase.blockedPrefixesList + snap.blockedPrefixes).map { it.trim().removeSuffix("*") }.filter { it.isNotEmpty() }.distinct()
            }

            val anyRuleActive = snap.slot0BlockAll || snap.slot1BlockAll ||
                snap.slot0BlockStrangers || snap.slot1BlockStrangers ||
                snap.slot0BlockMarkedSpam || snap.slot1BlockMarkedSpam ||
                finalBlacklist.isNotEmpty() || finalPrefixes.isNotEmpty()

            val effectiveEnabled = if (cleanBase.updatedAtMs == 0L) anyRuleActive else cleanBase.enabled || snap.slot0BlockAll || snap.slot1BlockAll

            return CallShieldEngine.sanitizePolicy(
                cleanBase.toBuilder()
                    .setEnabled(effectiveEnabled)
                    .clearSimRules()
                    .addSimRules(rule0)
                    .addSimRules(rule1)
                    .clearBlacklistNumbers()
                    .addAllBlacklistNumbers(finalBlacklist)
                    .clearWhitelistNumbers()
                    .addAllWhitelistNumbers(finalWhitelist)
                    .clearBlockedPrefixes()
                    .addAllBlockedPrefixes(finalPrefixes)
                    .build()
            )
        }

        /**
         * Writes an iPhone/Server-updated [CallShieldPolicy] back into ColorOS `Settings.Global` +
         * `BlackListProvider` (`bl_list`) and AOSP `BlockedNumberContract` so the native Android
         * Harassment UI and CellBridge remain 100% consistent in both directions.
         */
        fun pushPolicyToOemSystem(context: Context, policy: CallShieldPolicy) {
            val clean = CallShieldEngine.sanitizePolicy(policy)
            val cr = context.contentResolver

            // 1. Sync AOSP BlockedNumberContract when we hold ROLE_DIALER / system privileges
            syncAospBlockedNumbers(cr, if (clean.enabled) clean.blacklistNumbersList else emptyList())

            // 2. Sync ColorOS Settings.Global + BlackListProvider when running on ColorOS
            val colorOsAuth = resolveColorOsAuthority(context) ?: return
            val r0 = clean.simRulesList.firstOrNull { it.slotIndex == 0 } ?: CallShieldEngine.defaultSimRule(0)
            val r1 = clean.simRulesList.firstOrNull { it.slotIndex == 1 } ?: CallShieldEngine.defaultSimRule(1)

            val s0Active = clean.enabled && r0.enabled
            val s1Active = clean.enabled && r1.enabled

            fun putGlobalIfDiff(key: String, target: Int) {
                val cur = runCatching { Settings.Global.getInt(cr, key, -999) }.getOrDefault(-999)
                if (cur != target) {
                    runCatching { Settings.Global.putInt(cr, key, target) }
                }
            }

            // Always keep SIM1 & SIM2 on independent rule slots in ColorOS (`1` = independent rules)
            putGlobalIfDiff("oplus_customize_sim2_use_sim1_rules", 1)
            putGlobalIfDiff(
                "oplus_customize_harass_intercept_all_incoming_calls",
                encodeDualSimMask(s0Active && r0.blockAllIncoming, s1Active && r1.blockAllIncoming)
            )
            putGlobalIfDiff(
                "oplus_customize_harass_intercept_all_strangers_calls",
                encodeDualSimMask(s0Active && r0.blockStrangers, s1Active && r1.blockStrangers)
            )
            putGlobalIfDiff(
                "oplus_customize_harass_intercept_unknown",
                encodeDualSimMask(s0Active && r0.blockAnonymous, s1Active && r1.blockAnonymous)
            )
            val mark0 = s0Active && (r0.blockMarketing || r0.blockVirtualOperators)
            val mark1 = s1Active && (r1.blockMarketing || r1.blockVirtualOperators)
            putGlobalIfDiff("oplus_customize_harass_intercept_mark_number_enbale", encodeDualSimMask(mark0, mark1))
            putGlobalIfDiff("oplus_customize_harass_intercept_marked_number_v2_slot_0", if (mark0) 1 else 0)
            putGlobalIfDiff("oplus_customize_harass_intercept_marked_number_v2_slot_1", if (mark1) 1 else 0)
            putGlobalIfDiff(
                "oplus_customize_not_intercept_repeat_call",
                encodeDualSimMask(r0.allowRepeatedCalls, r1.allowRepeatedCalls)
            )
            putGlobalIfDiff(
                "oplus_customize_auto_open_and_close_all_strangers",
                encodeDualSimMask(s0Active && r0.quietHoursEnabled, s1Active && r1.quietHoursEnabled)
            )
            putGlobalIfDiff("oplus_customize_open_start_hour_all_strangers_0", (r0.quietStartMinute / 60).coerceIn(0, 23))
            putGlobalIfDiff("oplus_customize_open_start_minute_all_strangers_0", (r0.quietStartMinute % 60).coerceIn(0, 59))
            putGlobalIfDiff("oplus_customize_open_end_hour_all_strangers_0", (r0.quietEndMinute / 60).coerceIn(0, 23))
            putGlobalIfDiff("oplus_customize_open_end_minute_all_strangers_0", (r0.quietEndMinute % 60).coerceIn(0, 59))
            putGlobalIfDiff("oplus_customize_open_start_hour_all_strangers_1", (r1.quietStartMinute / 60).coerceIn(0, 23))
            putGlobalIfDiff("oplus_customize_open_start_minute_all_strangers_1", (r1.quietStartMinute % 60).coerceIn(0, 59))
            putGlobalIfDiff("oplus_customize_open_end_hour_all_strangers_1", (r1.quietEndMinute / 60).coerceIn(0, 23))
            putGlobalIfDiff("oplus_customize_open_end_minute_all_strangers_1", (r1.quietEndMinute % 60).coerceIn(0, 59))

            // Diff-sync ColorOS `bl_list` for Blacklist (1), Whitelist (2), and Blocked Prefixes (3)
            // Exclude read-only `romupdate_bl_list` items from `bl_list` writes so we don't duplicate ROM entries.
            val romSet = HashSet<String>()
            runCatching {
                cr.query(Uri.parse("content://$colorOsAuth/romupdate_bl_list"), arrayOf("number"), null, null, null)?.use { c ->
                    val idx = c.getColumnIndex("number")
                    while (c.moveToNext()) {
                        val n = if (idx >= 0) c.getString(idx)?.trim().orEmpty() else ""
                        if (n.isNotEmpty()) romSet.add(CallShieldEngine.normalizePhoneNumber(n))
                    }
                }
            }
            val userBlTargets = clean.blacklistNumbersList.filter {
                CallShieldEngine.normalizePhoneNumber(it) !in romSet
            }

            syncColorOsBlListType(cr, colorOsAuth, COLOROS_LIST_TYPE_BLACK, userBlTargets, isPrefix = false)
            syncColorOsBlListType(cr, colorOsAuth, COLOROS_LIST_TYPE_WHITE, clean.whitelistNumbersList, isPrefix = false)
            syncColorOsBlListType(cr, colorOsAuth, COLOROS_LIST_TYPE_PREFIX, clean.blockedPrefixesList, isPrefix = true)

            // Snapshot the post-push OEM state so periodic checks only emit genuine subsequent OEM deltas
            readOemSnapshot(context)?.let { saveLastOemSnapshot(context, it) }
        }

        private fun syncColorOsBlListType(
            cr: ContentResolver,
            authority: String,
            listType: Int,
            desiredItems: List<String>,
            isPrefix: Boolean
        ) {
            val uri = Uri.parse("content://$authority/bl_list")
            val existingRawByKey = LinkedHashMap<String, String>()
            runCatching {
                cr.query(
                    uri,
                    arrayOf("number"),
                    "list_type=?",
                    arrayOf(listType.toString()),
                    null
                )?.use { c ->
                    val idx = c.getColumnIndex("number")
                    while (c.moveToNext()) {
                        val raw = if (idx >= 0) c.getString(idx)?.trim().orEmpty() else ""
                        if (raw.isEmpty()) continue
                        val key = if (isPrefix) raw.removeSuffix("*") else CallShieldEngine.normalizePhoneNumber(raw).ifEmpty { raw }
                        existingRawByKey[key] = raw
                    }
                }
            }.onFailure {
                syncColorOsBlListTypeViaRoot(authority, listType, desiredItems, isPrefix)
                return
            }

            val desiredByKey = LinkedHashMap<String, String>()
            for (item in desiredItems) {
                val trimmed = item.trim().let { if (isPrefix) it.removeSuffix("*") else it }
                if (trimmed.isEmpty()) continue
                val key = if (isPrefix) trimmed else CallShieldEngine.normalizePhoneNumber(trimmed).ifEmpty { trimmed }
                desiredByKey.putIfAbsent(key, trimmed)
            }

            for ((existingKey, existingRaw) in existingRawByKey) {
                if (!desiredByKey.containsKey(existingKey)) {
                    runCatching {
                        cr.delete(uri, "number=? AND list_type=?", arrayOf(existingRaw, listType.toString()))
                    }
                }
            }
            for ((desiredKey, desiredRaw) in desiredByKey) {
                if (!existingRawByKey.containsKey(desiredKey)) {
                    runCatching {
                        val cv = ContentValues().apply {
                            put("number", desiredRaw)
                            put("list_type", listType)
                            put("block_type", COLOROS_BLOCK_TYPE_CALL_AND_SMS)
                        }
                        cr.insert(uri, cv)
                    }
                }
            }
        }

        private fun syncAospBlockedNumbers(cr: ContentResolver, desiredBlacklist: List<String>) {
            val uri = BlockedNumberContract.BlockedNumbers.CONTENT_URI
            val existingByNorm = LinkedHashMap<String, String>()
            val canQuery = runCatching {
                cr.query(
                    uri,
                    arrayOf(BlockedNumberContract.BlockedNumbers.COLUMN_ORIGINAL_NUMBER),
                    null,
                    null,
                    null
                )?.use { c ->
                    val idx = c.getColumnIndex(BlockedNumberContract.BlockedNumbers.COLUMN_ORIGINAL_NUMBER)
                    while (c.moveToNext()) {
                        val raw = if (idx >= 0) c.getString(idx)?.trim().orEmpty() else ""
                        if (raw.isNotEmpty()) {
                            existingByNorm[CallShieldEngine.normalizePhoneNumber(raw).ifEmpty { raw }] = raw
                        }
                    }
                }
                true
            }.getOrDefault(false)
            if (!canQuery) return

            val desiredByNorm = LinkedHashMap<String, String>()
            for (raw in desiredBlacklist) {
                val t = raw.trim()
                if (t.isNotEmpty()) {
                    desiredByNorm.putIfAbsent(CallShieldEngine.normalizePhoneNumber(t).ifEmpty { t }, t)
                }
            }
            for ((norm, existingRaw) in existingByNorm) {
                if (!desiredByNorm.containsKey(norm)) {
                    runCatching {
                        cr.delete(
                            uri,
                            "${BlockedNumberContract.BlockedNumbers.COLUMN_ORIGINAL_NUMBER}=?",
                            arrayOf(existingRaw)
                        )
                    }
                }
            }
            for ((norm, desiredRaw) in desiredByNorm) {
                if (!existingByNorm.containsKey(norm)) {
                    runCatching {
                        val cv = ContentValues().apply {
                            put(BlockedNumberContract.BlockedNumbers.COLUMN_ORIGINAL_NUMBER, desiredRaw)
                        }
                        cr.insert(uri, cv)
                    }
                }
            }
        }

        internal fun mergeUniquePhoneLists(primary: List<String>, secondary: List<String>): List<String> {
            val seenNorm = HashSet<String>()
            val out = mutableListOf<String>()
            for (raw in primary + secondary) {
                val trimmed = raw.trim()
                if (trimmed.isEmpty()) continue
                val key = CallShieldEngine.normalizePhoneNumber(trimmed).ifEmpty { trimmed }
                if (seenNorm.add(key)) {
                    out.add(trimmed)
                }
            }
            return out
        }

        internal fun policySemanticSignature(policy: CallShieldPolicy): String {
            val clean = CallShieldEngine.sanitizePolicy(policy)
            val sb = StringBuilder()
            sb.append("en=").append(clean.enabled).append('|')
            for (r in clean.simRulesList.sortedBy { it.slotIndex }) {
                sb.append("s").append(r.slotIndex).append(':')
                    .append(r.enabled).append(',')
                    .append(r.blockAllIncoming).append(',')
                    .append(r.blockAnonymous).append(',')
                    .append(r.blockStrangers).append(',')
                    .append(r.blockMarketing).append(',')
                    .append(r.blockVirtualOperators).append(',')
                    .append(r.blockInternational).append(',')
                    .append(r.allowRepeatedCalls).append(',')
                    .append(r.quietHoursEnabled).append(',')
                    .append(r.quietStartMinute).append(',')
                    .append(r.quietEndMinute).append('|')
            }
            sb.append("wl=").append(clean.whitelistNumbersList.map { CallShieldEngine.normalizePhoneNumber(it) }.sorted().joinToString(",")).append('|')
            sb.append("bl=").append(clean.blacklistNumbersList.map { CallShieldEngine.normalizePhoneNumber(it) }.sorted().joinToString(",")).append('|')
            sb.append("pf=").append(clean.blockedPrefixesList.map { it.trim().removeSuffix("*") }.sorted().joinToString(","))
            return sb.toString()
        }

        private fun syncColorOsBlListTypeViaRoot(
            authority: String,
            listType: Int,
            desiredItems: List<String>,
            isPrefix: Boolean
        ) {
            if (!isRootShellAvailable()) return
            runCatching {
                val queryProc = ProcessBuilder(
                    "su",
                    "-c",
                    "content query --uri content://$authority/bl_list --projection number --where \"list_type=$listType\" 2>/dev/null"
                ).redirectErrorStream(true).start()
                if (!queryProc.waitFor(3, TimeUnit.SECONDS) || queryProc.exitValue() != 0) return
                val existingRawByKey = LinkedHashMap<String, String>()
                val numRegex = Regex("""number=([^,\r\n]+)""")
                for (line in queryProc.inputStream.bufferedReader().readText().lineSequence()) {
                    if (!line.startsWith("Row:")) continue
                    val raw = numRegex.find(line)?.groupValues?.get(1)?.trim().orEmpty()
                    if (raw.isEmpty() || raw == "NULL") continue
                    val key = if (isPrefix) raw.removeSuffix("*") else CallShieldEngine.normalizePhoneNumber(raw).ifEmpty { raw }
                    existingRawByKey[key] = raw
                }

                val desiredByKey = LinkedHashMap<String, String>()
                for (item in desiredItems) {
                    val trimmed = item.trim().let { if (isPrefix) it.removeSuffix("*") else it }
                    if (trimmed.isEmpty()) continue
                    val key = if (isPrefix) trimmed else CallShieldEngine.normalizePhoneNumber(trimmed).ifEmpty { trimmed }
                    desiredByKey.putIfAbsent(key, trimmed)
                }

                val cmds = mutableListOf<String>()
                for ((existingKey, existingRaw) in existingRawByKey) {
                    if (!desiredByKey.containsKey(existingKey)) {
                        val safe = existingRaw.filter { it.isDigit() || it == '+' || it == '*' }
                        if (safe.isNotEmpty()) {
                            cmds.add("content delete --uri content://$authority/bl_list --where \"number='$safe' AND list_type=$listType\"")
                        }
                    }
                }
                for ((desiredKey, desiredRaw) in desiredByKey) {
                    if (!existingRawByKey.containsKey(desiredKey)) {
                        val safe = desiredRaw.filter { it.isDigit() || it == '+' }
                        if (safe.isNotEmpty()) {
                            cmds.add("content insert --uri content://$authority/bl_list --bind number:s:$safe --bind list_type:i:$listType --bind block_type:i:$COLOROS_BLOCK_TYPE_CALL_AND_SMS")
                        }
                    }
                }
                if (cmds.isNotEmpty()) {
                    val p = ProcessBuilder("su", "-c", cmds.joinToString(" && ")).redirectErrorStream(true).start()
                    p.waitFor(4, TimeUnit.SECONDS)
                }
            }
        }

        private fun syncPrefs(context: Context) =
            (context.createDeviceProtectedStorageContext() ?: context)
                .getSharedPreferences(SYNC_PREFS_NAME, Context.MODE_PRIVATE)

        private fun saveLastOemSnapshot(context: Context, snap: OemHarassmentSnapshot) {
            runCatching {
                val obj = JSONObject().apply {
                    put("colorOsAvailable", snap.colorOsAvailable)
                    put("aospBlockedQuerySucceeded", snap.aospBlockedQuerySucceeded)
                    put("colorOsListQuerySucceeded", snap.colorOsListQuerySucceeded)
                    put("slot0BlockAll", snap.slot0BlockAll)
                    put("slot1BlockAll", snap.slot1BlockAll)
                    put("slot0BlockStrangers", snap.slot0BlockStrangers)
                    put("slot1BlockStrangers", snap.slot1BlockStrangers)
                    put("slot0BlockAnonymous", snap.slot0BlockAnonymous)
                    put("slot1BlockAnonymous", snap.slot1BlockAnonymous)
                    put("slot0BlockMarkedSpam", snap.slot0BlockMarkedSpam)
                    put("slot1BlockMarkedSpam", snap.slot1BlockMarkedSpam)
                    put("slot0AllowRepeated", snap.slot0AllowRepeated)
                    put("slot1AllowRepeated", snap.slot1AllowRepeated)
                    put("slot0QuietHoursEnabled", snap.slot0QuietHoursEnabled)
                    put("slot1QuietHoursEnabled", snap.slot1QuietHoursEnabled)
                    put("slot0QuietStartMin", snap.slot0QuietStartMin)
                    put("slot0QuietEndMin", snap.slot0QuietEndMin)
                    put("slot1QuietStartMin", snap.slot1QuietStartMin)
                    put("slot1QuietEndMin", snap.slot1QuietEndMin)
                    put("blacklistNumbers", JSONArray(snap.blacklistNumbers))
                    put("romUpdateBlacklistNumbers", JSONArray(snap.romUpdateBlacklistNumbers))
                    put("whitelistNumbers", JSONArray(snap.whitelistNumbers))
                    put("blockedPrefixes", JSONArray(snap.blockedPrefixes))
                }
                syncPrefs(context).edit().putString(KEY_LAST_SNAPSHOT_JSON, obj.toString()).apply()
            }
        }

        private fun loadLastOemSnapshot(context: Context): OemHarassmentSnapshot? {
            val raw = syncPrefs(context).getString(KEY_LAST_SNAPSHOT_JSON, null) ?: return null
            return runCatching {
                val obj = JSONObject(raw)
                fun arr(key: String): List<String> {
                    val ja = obj.optJSONArray(key) ?: return emptyList()
                    return (0 until ja.length()).mapNotNull { ja.optString(it)?.takeIf(String::isNotEmpty) }
                }
                OemHarassmentSnapshot(
                    colorOsAvailable = obj.optBoolean("colorOsAvailable", false),
                    aospBlockedQuerySucceeded = obj.optBoolean("aospBlockedQuerySucceeded", true),
                    colorOsListQuerySucceeded = obj.optBoolean("colorOsListQuerySucceeded", false),
                    slot0BlockAll = obj.optBoolean("slot0BlockAll", false),
                    slot1BlockAll = obj.optBoolean("slot1BlockAll", false),
                    slot0BlockStrangers = obj.optBoolean("slot0BlockStrangers", false),
                    slot1BlockStrangers = obj.optBoolean("slot1BlockStrangers", false),
                    slot0BlockAnonymous = obj.optBoolean("slot0BlockAnonymous", true),
                    slot1BlockAnonymous = obj.optBoolean("slot1BlockAnonymous", true),
                    slot0BlockMarkedSpam = obj.optBoolean("slot0BlockMarkedSpam", true),
                    slot1BlockMarkedSpam = obj.optBoolean("slot1BlockMarkedSpam", true),
                    slot0AllowRepeated = obj.optBoolean("slot0AllowRepeated", true),
                    slot1AllowRepeated = obj.optBoolean("slot1AllowRepeated", true),
                    slot0QuietHoursEnabled = obj.optBoolean("slot0QuietHoursEnabled", false),
                    slot1QuietHoursEnabled = obj.optBoolean("slot1QuietHoursEnabled", false),
                    slot0QuietStartMin = obj.optInt("slot0QuietStartMin", 23 * 60),
                    slot0QuietEndMin = obj.optInt("slot0QuietEndMin", 8 * 60),
                    slot1QuietStartMin = obj.optInt("slot1QuietStartMin", 23 * 60),
                    slot1QuietEndMin = obj.optInt("slot1QuietEndMin", 8 * 60),
                    blacklistNumbers = arr("blacklistNumbers"),
                    romUpdateBlacklistNumbers = arr("romUpdateBlacklistNumbers"),
                    whitelistNumbers = arr("whitelistNumbers"),
                    blockedPrefixes = arr("blockedPrefixes")
                )
            }.getOrNull()
        }
    }
}
