package com.cellbridge.agent.hardware

import android.annotation.SuppressLint
import android.content.Context
import android.os.Build
import android.os.SystemClock
import android.telephony.ServiceState
import android.telephony.SignalStrength
import android.telephony.SubscriptionManager
import android.telephony.TelephonyCallback
import android.telephony.TelephonyManager
import android.telephony.ims.ImsManager
import android.util.Log
import com.cellbridge.agent.proto.v1.AudioEngineTelemetry
import com.cellbridge.agent.proto.v1.BatteryTelemetry
import com.cellbridge.agent.proto.v1.SimCardStatus
import com.cellbridge.agent.proto.v1.SimStatusSync
import com.cellbridge.agent.telecom.DualSimTelecomController
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors

/**
 * Real-time Dual-SIM RF, VoLTE/IMS, and 5G NR telemetry monitor for OnePlus 11 (PHB110).
 */
class SimStateMonitor(
    private val context: Context,
    private val guardian: HardwareGuardian,
    private val audioTelemetryProvider: () -> AudioEngineTelemetry,
    private val onSyncReady: (SimStatusSync) -> Unit
) {

    private val telephonyManager = context.getSystemService(TelephonyManager::class.java)
    private val subscriptionManager = context.getSystemService(SubscriptionManager::class.java)
    private val simController = DualSimTelecomController(context)
    private val callbackExecutor = Executors.newSingleThreadExecutor()

    private val registeredCallbacks = ConcurrentHashMap<Int, TelephonyCallback>()
    private val signalCacheDbm = ConcurrentHashMap<Int, Int>()
    private val signalCacheLevel = ConcurrentHashMap<Int, Int>()
    private val serviceStateCache = ConcurrentHashMap<Int, ServiceState>()

    private val subChangedListener = object : SubscriptionManager.OnSubscriptionsChangedListener() {
        override fun onSubscriptionsChanged() {
            refreshCallbackRegistrations()
            emitCurrentSnapshot()
        }
    }

    @SuppressLint("MissingPermission")
    fun start() {
        runCatching {
            subscriptionManager?.addOnSubscriptionsChangedListener(callbackExecutor, subChangedListener)
        }
        refreshCallbackRegistrations()
        emitCurrentSnapshot()
    }

    fun stop() {
        runCatching {
            subscriptionManager?.removeOnSubscriptionsChangedListener(subChangedListener)
        }
        for ((subId, cb) in registeredCallbacks) {
            runCatching {
                telephonyManager?.createForSubscriptionId(subId)?.unregisterTelephonyCallback(cb)
            }
        }
        registeredCallbacks.clear()
    }

    @SuppressLint("MissingPermission")
    private fun refreshCallbackRegistrations() {
        val activeAccounts = simController.listActiveSimAccounts()
        val activeSubIds = activeAccounts.map { it.subId }.toSet()

        // Remove stale listeners
        for ((subId, cb) in registeredCallbacks) {
            if (subId !in activeSubIds) {
                runCatching {
                    telephonyManager?.createForSubscriptionId(subId)?.unregisterTelephonyCallback(cb)
                }
                registeredCallbacks.remove(subId)
            }
        }

        // Register per-SIM TelephonyCallback (Android 12+ / MinSDK 33)
        for (sub in activeAccounts) {
            if (registeredCallbacks.containsKey(sub.subId)) continue
            runCatching {
                val subTm = telephonyManager.createForSubscriptionId(sub.subId)
                val cb = PerSimTelephonyCallback(sub.subId)
                subTm.registerTelephonyCallback(callbackExecutor, cb)
                registeredCallbacks[sub.subId] = cb
            }.onFailure { err ->
                Log.w(TAG, "registerTelephonyCallback(subId=${sub.subId}) failed: ${err.message}")
            }
        }
    }

    @SuppressLint("MissingPermission")
    fun buildSnapshot(batteryOverride: BatteryTelemetry? = null): SimStatusSync {
        val accounts = simController.listActiveSimAccounts()
        val simProtos = ArrayList<SimCardStatus>(accounts.size)
        var allHealthy = true

        for (meta in accounts) {
            val subTm = telephonyManager.createForSubscriptionId(meta.subId)
            val svcState = serviceStateCache[meta.subId] ?: runCatching { subTm.serviceState }.getOrNull()
            val inService = svcState?.state == ServiceState.STATE_IN_SERVICE

            val sigStrength = runCatching { subTm.signalStrength }.getOrNull()
            val dbm = signalCacheDbm[meta.subId] ?: extractDbm(sigStrength)
            val level = signalCacheLevel[meta.subId] ?: (sigStrength?.level ?: 0)
            val netType = runCatching { networkTypeLabel(subTm.dataNetworkType) }.getOrDefault("UNKNOWN")
            val volteReg = checkImsRegistered(meta.subId, inService)

            if (!inService) {
                allHealthy = false
            }

            simProtos.add(
                SimCardStatus.newBuilder()
                    .setSlotIndex(meta.slotIndex)
                    .setSubId(meta.subId)
                    .setCarrierName(meta.carrierName)
                    .setPhoneNumber(meta.phoneNumber)
                    .setNetworkType(netType)
                    .setVolteRegistered(volteReg)
                    .setSignalDbm(dbm)
                    .setSignalLevel(level)
                    .setInService(inService)
                    .build()
            )
        }

        guardian.notifyRadioServiceHealth(
            anySimPresent = accounts.isNotEmpty(),
            allHealthyOrRegistered = allHealthy
        )

        val battery = batteryOverride ?: guardian.readCurrentBatteryTelemetry()
        return SimStatusSync.newBuilder()
            .addAllSims(simProtos)
            .setBattery(battery)
            .setAudio(audioTelemetryProvider())
            .setDeviceModel(Build.MODEL.ifBlank { "PHB110" })
            .setOsVersion("${Build.VERSION.RELEASE} (${Build.DISPLAY})")
            .setUptimeSeconds(SystemClock.elapsedRealtime() / 1000L)
            .setBasebandHealCount(guardian.basebandHealCount.get())
            .build()
    }

    fun emitCurrentSnapshot(batteryOverride: BatteryTelemetry? = null) {
        val snap = buildSnapshot(batteryOverride)
        onSyncReady(snap)
    }

    private inner class PerSimTelephonyCallback(private val subId: Int) :
        TelephonyCallback(),
        TelephonyCallback.ServiceStateListener,
        TelephonyCallback.SignalStrengthsListener {

        override fun onServiceStateChanged(serviceState: ServiceState) {
            serviceStateCache[subId] = serviceState
            emitCurrentSnapshot()
        }

        override fun onSignalStrengthsChanged(signalStrength: SignalStrength) {
            signalCacheDbm[subId] = extractDbm(signalStrength)
            signalCacheLevel[subId] = signalStrength.level
            emitCurrentSnapshot()
        }
    }

    private fun extractDbm(ss: SignalStrength?): Int {
        if (ss == null) return -110
        val cellDbm = ss.cellSignalStrengths
            .map { it.dbm }
            .firstOrNull { it in -140..-40 }
        return cellDbm ?: -105
    }

    @SuppressLint("MissingPermission")
    private fun checkImsRegistered(subId: Int, inService: Boolean): Boolean {
        if (!inService) return false
        return runCatching {
            val imsMgr = context.getSystemService(ImsManager::class.java)
            val mmTel = imsMgr?.getImsMmTelManager(subId) ?: return inService
            // Use reflection via HiddenApiBypass to query synchronous isAvailable / registration state if accessible
            val m = mmTel.javaClass.getDeclaredMethod("isCapable", Int::class.javaPrimitiveType)
            m.isAccessible = true
            (m.invoke(mmTel, 1 /* CAPABILITY_TYPE_VOICE */) as? Boolean) ?: inService
        }.getOrDefault(inService)
    }

    private fun networkTypeLabel(type: Int): String = when (type) {
        TelephonyManager.NETWORK_TYPE_NR -> "5G NR"
        TelephonyManager.NETWORK_TYPE_LTE -> "4G LTE"
        TelephonyManager.NETWORK_TYPE_IWLAN -> "VoWiFi"
        TelephonyManager.NETWORK_TYPE_HSPAP,
        TelephonyManager.NETWORK_TYPE_UMTS -> "3G WCDMA"
        TelephonyManager.NETWORK_TYPE_EDGE,
        TelephonyManager.NETWORK_TYPE_GPRS -> "2G GSM"
        else -> "CELLULAR"
    }

    companion object {
        private const val TAG = "SimStateMonitor"
    }
}
