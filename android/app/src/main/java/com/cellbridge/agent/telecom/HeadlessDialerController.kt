package com.cellbridge.agent.telecom

import android.app.role.RoleManager
import android.content.Context
import android.content.Intent
import android.telecom.TelecomManager
import android.util.Log
import java.util.concurrent.TimeUnit

/**
 * Manages Pure-Background Headless Call Mode (`ROLE_DIALER`).
 *
 * Why Android pops up the foreground phone UI by default:
 * As long as the stock OEM dialer (e.g. ColorOS `com.android.contacts`, Google Dialer, Samsung InCallUI)
 * holds `RoleManager.ROLE_DIALER`, `TelecomManager` (`InCallController`) always binds the OEM dialer
 * alongside any non-UI `CONTROL_INCALL_EXPERIENCE` companion service, and the OEM dialer immediately
 * wakes the screen and launches its full-screen InCallActivity.
 *
 * When `com.cellbridge.agent` holds `ROLE_DIALER` via [HeadlessInCallService] (`IN_CALL_SERVICE_UI=true`,
 * `IN_CALL_SERVICE_RINGING=true`):
 * 1. `TelecomManager` binds [HeadlessInCallService] INSTEAD of the stock OEM dialer UI.
 * 2. Outbound (`placeCall`) and inbound cellular calls execute 100% silently in the background with
 *    zero foreground Activity popup, zero screen wake-up, and zero local gateway ringtone.
 */
object HeadlessDialerController {
    private const val TAG = "HeadlessDialer"

    private val KNOWN_OEM_DIALERS = listOf(
        "com.android.contacts",          // ColorOS / OxygenOS / RealmeUI / MIUI
        "com.oplus.dialer",              // Newer Oplus dialer package
        "com.google.android.dialer",     // Google Pixel / Xiaomi Global / Motorola / Sony
        "com.samsung.android.dialer",    // Samsung OneUI
        "com.android.dialer"             // AOSP / LineageOS
    )

    fun isCellBridgeDefaultDialer(context: Context): Boolean {
        val tm = context.getSystemService(TelecomManager::class.java)
        val current = runCatching { tm?.defaultDialerPackage.orEmpty() }.getOrDefault("")
        if (current == context.packageName) return true
        val rm = context.getSystemService(RoleManager::class.java)
        return runCatching { rm?.isRoleHeld(RoleManager.ROLE_DIALER) == true }.getOrDefault(false)
    }

    fun currentDefaultDialer(context: Context): String {
        val tm = context.getSystemService(TelecomManager::class.java)
        return runCatching { tm?.defaultDialerPackage.orEmpty() }.getOrDefault("").ifBlank { "unknown" }
    }

    /**
     * Attempts silent activation via privileged root shell (`cmd role` + `cmd telecom`), returning true
     * if `com.cellbridge.agent` is now the active default dialer. Falls back to [buildRoleRequestIntent]
     * when `su` is not granted to the app UID.
     */
    fun enableHeadlessModeViaRootIfAvailable(context: Context): Boolean {
        if (isCellBridgeDefaultDialer(context)) return true
        val pkg = context.packageName
        val cmd = "cmd role add-role-holder --user 0 android.app.role.DIALER $pkg 0 >/dev/null 2>&1; " +
            "cmd telecom set-default-dialer $pkg >/dev/null 2>&1"
        execRoot(cmd)
        val ok = isCellBridgeDefaultDialer(context)
        if (ok) {
            Log.i(TAG, "Activated pure-background headless dialer mode ($pkg holds ROLE_DIALER)")
        }
        return ok
    }

    /**
     * Restores the stock OEM dialer so foreground phone UI is shown again on the Android handset.
     */
    fun restoreStockOemDialerViaRoot(context: Context, preferredPreviousDialer: String = ""): Boolean {
        val tm = context.getSystemService(TelecomManager::class.java)
        val sysDialer = runCatching {
            val m = TelecomManager::class.java.getDeclaredMethod("getSystemDialerPackage")
            m.isAccessible = true
            (m.invoke(tm) as? String).orEmpty()
        }.getOrDefault("")

        val candidates = buildList {
            if (preferredPreviousDialer.isNotBlank() && preferredPreviousDialer != context.packageName) {
                add(preferredPreviousDialer)
            }
            if (sysDialer.isNotBlank() && sysDialer != context.packageName) {
                add(sysDialer)
            }
            addAll(KNOWN_OEM_DIALERS)
        }.distinct()

        val pm = context.packageManager
        val targetOem = candidates.firstOrNull { cand ->
            runCatching { pm.getPackageInfo(cand, 0); true }.getOrDefault(false)
        } ?: "com.android.contacts"

        val cmd = "cmd telecom set-default-dialer default >/dev/null 2>&1; " +
            "cmd role remove-role-holder --user 0 android.app.role.DIALER ${context.packageName} 0 >/dev/null 2>&1; " +
            "cmd role add-role-holder --user 0 android.app.role.DIALER $targetOem 0 >/dev/null 2>&1; " +
            "cmd telecom set-default-dialer $targetOem >/dev/null 2>&1"
        execRoot(cmd)
        return !isCellBridgeDefaultDialer(context)
    }

    fun buildRoleRequestIntent(context: Context): Intent? {
        val rm = context.getSystemService(RoleManager::class.java) ?: return null
        return runCatching {
            if (rm.isRoleAvailable(RoleManager.ROLE_DIALER)) {
                rm.createRequestRoleIntent(RoleManager.ROLE_DIALER)
            } else {
                null
            }
        }.getOrNull()
    }

    private fun execRoot(shellCmd: String): Boolean {
        return runCatching {
            val proc = ProcessBuilder("su", "-c", shellCmd).redirectErrorStream(true).start()
            proc.waitFor(6, TimeUnit.SECONDS) && proc.exitValue() == 0
        }.getOrDefault(false)
    }
}

/**
 * Headless Default-Dialer InCallService (`IN_CALL_SERVICE_UI=true`, `IN_CALL_SERVICE_RINGING=true`).
 * Never launches any foreground Activity and suppresses physical handset ringtone/vibration so
 * outbound and inbound calls run 100% invisibly in the background on unattended Android gateways.
 */
class HeadlessInCallService : BridgeInCallService()
