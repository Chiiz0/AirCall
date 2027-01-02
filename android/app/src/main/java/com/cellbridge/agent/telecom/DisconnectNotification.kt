package com.cellbridge.agent.telecom

import android.content.pm.ApplicationInfo
import android.os.Bundle
import android.telecom.Call
import android.telephony.TelephonyManager
import android.util.Log
import com.cellbridge.agent.config.QuietGatewaySettings

/**
 * ColorOS Telecom 16.23.1 calls shouldRingForContact again at DISCONNECTED,
 * before notifying InCallService. It consults the per-call suppression extra.
 * This is deliberately gated by firmware: Android does not guarantee that an
 * InCallService can prevent a disconnect wake with this extra.
 */
internal class DisconnectNotification {
    private var submitted = false
    private var activeAttempted = false
    private var confirmed = false

    fun arm(service: BridgeInCallService, settings: QuietGatewaySettings, call: Call) {
        if (service !is HeadlessInCallService || !settings.enabled ||
            !settings.hasCallVibration) return
        runCatching {
            val details = call.details ?: return
            val extras = details.extras
            // Some builds replace the initial ringing snapshot on connect.
            // If it explicitly reverted to false, allow one ACTIVE correction.
            val active = details.state == Call.STATE_ACTIVE
            if (submitted && (!active || activeAttempted ||
                    extras?.containsKey(Call.EXTRA_IS_SUPPRESSED_BY_DO_NOT_DISTURB) != true)) return
            if (extras?.getBoolean(Call.EXTRA_IS_SUPPRESSED_BY_DO_NOT_DISTURB) == true) return
            if (!supportedCall(service, settings, details)) return
            if (active) activeAttempted = true
            call.putExtras(Bundle().apply {
                putBoolean(Call.EXTRA_IS_SUPPRESSED_BY_DO_NOT_DISTURB, true)
            })
            submitted = true
            Log.i(TAG, "Requested quiet disconnect at state=${details.state}")
        }.onFailure { Log.w(TAG, "Per-call wake prevention unavailable: ${it.javaClass.simpleName}") }
    }

    // The issuing InCallService is excluded from its own extras callback.
    // Observe later natural updates; never poll or keep rewriting a lost flag.
    fun observe(details: Call.Details?) {
        if (!submitted || confirmed) return
        if (details?.extras?.getBoolean(Call.EXTRA_IS_SUPPRESSED_BY_DO_NOT_DISTURB) == true) {
            confirmed = true
            Log.i(TAG, "Quiet disconnect extra observed")
        }
    }

    companion object {
        private const val TAG = "AirCallDisplay"
        private const val SKIP_PROPERTIES = Call.Details.PROPERTY_EMERGENCY_CALLBACK_MODE or
            Call.Details.PROPERTY_NETWORK_IDENTIFIED_EMERGENCY_CALL or Call.Details.PROPERTY_SELF_MANAGED or
            Call.Details.PROPERTY_CONFERENCE or Call.Details.PROPERTY_IS_EXTERNAL_CALL

        internal fun supportedCall(service: BridgeInCallService, settings: QuietGatewaySettings,
                                   details: Call.Details): Boolean {
            if (service !is HeadlessInCallService || !settings.enabled || !settings.hasCallVibration ||
                details.accountHandle?.componentName?.packageName != "com.android.phone" ||
                !HeadlessDialerController.isCellBridgeDefaultDialer(service)) return false
            val info = service.packageManager.getPackageInfo("com.android.server.telecom", 0)
            if (info.applicationInfo?.flags?.and(ApplicationInfo.FLAG_SYSTEM) != ApplicationInfo.FLAG_SYSTEM) return false
            val number = details.handle?.takeIf { it.scheme == "tel" }?.schemeSpecificPart
            if (number.isNullOrBlank()) {
                if (details.callDirection != Call.Details.DIRECTION_INCOMING) return false
            } else if (number.any { it == '*' || it == '#' } ||
                service.getSystemService(TelephonyManager::class.java).isEmergencyNumber(number)) return false
            return eligible(info.longVersionCode, details.state, details.callProperties,
                details.extras?.keySet().orEmpty(), settings.enabled)
        }

        // This OEM's generic putExtras path can change these fields even if
        // they are absent from the new bundle. Do not touch such calls.
        internal fun eligible(version: Long, state: Int, properties: Int, keys: Set<String>,
                              dedicated: Boolean): Boolean =
            dedicated && version == 16_023_001L &&
                (state == Call.STATE_RINGING || state == Call.STATE_DIALING ||
                    state == Call.STATE_CONNECTING || state == Call.STATE_ACTIVE || state == Call.STATE_HOLDING) &&
                (properties and SKIP_PROPERTIES) == 0 &&
                "android.telecom.extra.DO_NOT_LOG_CALL" !in keys &&
                "android.telecom.extra.REMOTE_PHONE_ACCOUNT_HANDLE" !in keys
    }
}
