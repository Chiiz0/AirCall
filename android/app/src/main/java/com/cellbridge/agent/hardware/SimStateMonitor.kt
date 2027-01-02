package com.cellbridge.agent.hardware

import android.annotation.SuppressLint
import android.content.Context
import android.os.Build
import android.os.SystemClock
import android.telephony.CarrierConfigManager
import android.telephony.CellSignalStrengthLte
import android.telephony.CellSignalStrengthNr
import android.telephony.NetworkRegistrationInfo
import android.telephony.ServiceState
import android.telephony.SignalStrength
import android.telephony.SubscriptionManager
import android.telephony.TelephonyCallback
import android.telephony.TelephonyManager
import android.telephony.ims.ImsManager
import android.telephony.ims.ImsMmTelManager
import android.telephony.ims.ImsReasonInfo
import android.telephony.ims.RegistrationManager
import android.util.Log
import com.cellbridge.agent.CellBridgeApplication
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
    private val registeredImsCallbacks = ConcurrentHashMap<Int, RegistrationManager.RegistrationCallback>()
    private val imsRegisteredCache = ConcurrentHashMap<Int, Boolean>()
    private val everImsRegisteredSubIds = ConcurrentHashMap.newKeySet<Int>()
    private val signalCache = ConcurrentHashMap<Int, SignalStrength>()
    private val nrConfigs = ConcurrentHashMap<Int, NrConfig>()
    private val serviceStateCache = ConcurrentHashMap<Int, ServiceState>()
    @Volatile
    private var lastSignalOnlyEmitMs: Long = 0L

    private val subChangedListener = object : SubscriptionManager.OnSubscriptionsChangedListener() {
        override fun onSubscriptionsChanged() {
            nrConfigs.clear()
            refreshCallbackRegistrations()
            emitCurrentSnapshot()
        }
    }

    @SuppressLint("MissingPermission")
    fun start() {
        CellBridgeApplication.unlockHiddenApis()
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
        signalCache.clear()
        nrConfigs.clear()
        serviceStateCache.clear()

        val imsMgr = context.getSystemService(ImsManager::class.java)
        for ((subId, imsCb) in registeredImsCallbacks) {
            runCatching {
                imsMgr?.getImsMmTelManager(subId)?.unregisterImsRegistrationCallback(imsCb)
            }
        }
        registeredImsCallbacks.clear()
        runCatching { callbackExecutor.shutdownNow() }
    }

    @SuppressLint("MissingPermission")
    private fun refreshCallbackRegistrations() {
        val activeAccounts = simController.listActiveSimAccounts()
        val activeSubIds = activeAccounts.map { it.subId }.toSet()
        val imsMgr = context.getSystemService(ImsManager::class.java)

        // Remove stale listeners
        for ((subId, cb) in registeredCallbacks) {
            if (subId !in activeSubIds) {
                runCatching {
                    telephonyManager?.createForSubscriptionId(subId)?.unregisterTelephonyCallback(cb)
                }
                registeredCallbacks.remove(subId)
                signalCache.remove(subId)
                nrConfigs.remove(subId)
                serviceStateCache.remove(subId)
            }
        }
        for ((subId, imsCb) in registeredImsCallbacks) {
            if (subId !in activeSubIds) {
                runCatching {
                    imsMgr?.getImsMmTelManager(subId)?.unregisterImsRegistrationCallback(imsCb)
                }
                registeredImsCallbacks.remove(subId)
                imsRegisteredCache.remove(subId)
                everImsRegisteredSubIds.remove(subId)
            }
        }

        // Register per-SIM TelephonyCallback + IMS VoLTE RegistrationCallback (Android 13+ / MinSDK 33)
        for (sub in activeAccounts) {
            if (!registeredCallbacks.containsKey(sub.subId)) {
                runCatching {
                    val subTm = telephonyManager.createForSubscriptionId(sub.subId)
                    val cb = PerSimTelephonyCallback(sub.subId)
                    subTm.registerTelephonyCallback(callbackExecutor, cb)
                    registeredCallbacks[sub.subId] = cb
                }.onFailure { err ->
                    Log.w(TAG, "registerTelephonyCallback(subId=${sub.subId}) failed: ${err.message}")
                }
            }

            if (!registeredImsCallbacks.containsKey(sub.subId)) {
                runCatching {
                    val mmTel = imsMgr?.getImsMmTelManager(sub.subId)
                    if (mmTel != null) {
                        val imsCb = object : RegistrationManager.RegistrationCallback() {
                            override fun onRegistered(imsTransportType: Int) {
                                imsRegisteredCache[sub.subId] = true
                                everImsRegisteredSubIds.add(sub.subId)
                                emitCurrentSnapshot()
                            }

                            override fun onUnregistered(info: ImsReasonInfo) {
                                imsRegisteredCache[sub.subId] = false
                                emitCurrentSnapshot()
                            }
                        }
                        mmTel.registerImsRegistrationCallback(callbackExecutor, imsCb)
                        registeredImsCallbacks[sub.subId] = imsCb
                    }
                }.onFailure { err ->
                    Log.w(TAG, "registerImsRegistrationCallback(subId=${sub.subId}) warning: ${err.message}")
                }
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

            val netType = runCatching {
                val dataNet = runCatching { subTm.dataNetworkType }.getOrDefault(TelephonyManager.NETWORK_TYPE_UNKNOWN)
                val voiceNet = runCatching { subTm.voiceNetworkType }.getOrDefault(TelephonyManager.NETWORK_TYPE_UNKNOWN)
                val regTechs = svcState?.networkRegistrationInfoList
                    ?.map { it.accessNetworkTechnology }
                    .orEmpty()
                resolveBestNetworkType(dataNet, voiceNet, regTechs)
            }.getOrDefault(TelephonyManager.NETWORK_TYPE_UNKNOWN)
            val strength = signalCache[meta.subId] ?: runCatching { subTm.signalStrength }.getOrNull()
            val signal = readSignal(meta.subId, strength, netType, inService)
            val volteReg = checkImsRegistered(meta.subId, inService)
            val hasCsVoiceReg = svcState?.networkRegistrationInfoList?.any { reg ->
                reg.domain == NetworkRegistrationInfo.DOMAIN_CS && reg.isNetworkRegistered
            } == true
            val isRoaming = svcState?.roaming == true

            // Trigger 180s baseband watchdog when out-of-service, or when a VoLTE-provisioned SIM drops IMS without CS voice fallback
            if (!isSimRadioHealthy(
                    inService = inService,
                    volteRegistered = volteReg,
                    everHadVolte = meta.subId in everImsRegisteredSubIds,
                    hasCsVoiceOrRoamingReg = hasCsVoiceReg || (inService && isRoaming)
                )
            ) {
                allHealthy = false
            }

            simProtos.add(
                SimCardStatus.newBuilder()
                    .setSlotIndex(meta.slotIndex)
                    .setSubId(meta.subId)
                    .setCarrierName(meta.carrierName)
                    .setPhoneNumber(meta.phoneNumber)
                    .setNetworkType(networkTypeLabel(netType))
                    .setVolteRegistered(volteReg)
                    .setSignalDbm(signal.dbm)
                    .setSignalLevel(signal.level)
                    .setInService(inService)
                    .setIccidSuffix(meta.iccidSuffix)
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
            .setDeviceModel(DeviceProfile.displayModelLabel())
            .setOsVersion(DeviceProfile.displayOsAndSocSummary())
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
            if (registeredCallbacks[subId] !== this) return
            val previous = serviceStateCache.put(subId, serviceState)
            if (previous?.state != serviceState.state) signalCache.remove(subId)
            emitCurrentSnapshot()
        }

        override fun onSignalStrengthsChanged(signalStrength: SignalStrength) {
            if (registeredCallbacks[subId] !== this) return
            val previous = signalCache.put(subId, signalStrength)
            // A vendor threshold can be crossed without changing Android's generic level.
            val thresholds = nrConfigs[subId]?.thresholds
            val levelChanged = previous?.level != signalStrength.level ||
                (thresholds != null && previous.nrLevel(thresholds) != signalStrength.nrLevel(thresholds))

            val now = SystemClock.elapsedRealtime()
            // Emit immediately if visible signal bar level (0..4) changed; otherwise debounce 1-2 dBm RF jitter to 15s
            if (levelChanged || now - lastSignalOnlyEmitMs >= SIGNAL_DEBOUNCE_INTERVAL_MS) {
                lastSignalOnlyEmitMs = now
                emitCurrentSnapshot()
            }
        }
    }

    private fun readSignal(subId: Int, strength: SignalStrength?, networkType: Int, inService: Boolean): SimSignal {
        if (!inService || strength == null) return SimSignal.UNKNOWN
        val level = strength.level.takeIf { it in 0..4 } ?: 0
        if (networkType == TelephonyManager.NETWORK_TYPE_NR) {
            val rsrp = strength.nrRsrp() ?: return SimSignal(0, level)
            return SimSignal.fromNr(rsrp, nrThresholds(subId, rsrp, level)) ?: SimSignal(rsrp, level)
        }
        // The list is unordered. Don't pair an unrelated secondary radio's dBm with the primary bars.
        val cell = strength.cellSignalStrengths.firstOrNull {
            it.level == level && it.dbm in SimSignal.VALID_DBM &&
                (networkType != TelephonyManager.NETWORK_TYPE_LTE || it is CellSignalStrengthLte)
        }
        return SimSignal(cell?.dbm ?: 0, level)
    }

    private fun SignalStrength.nrRsrp(): Int? =
        getCellSignalStrengths(CellSignalStrengthNr::class.java)
            .firstOrNull { it.ssRsrp in SimSignal.VALID_DBM }?.ssRsrp

    private fun SignalStrength.nrLevel(thresholds: IntArray): Int? =
        nrRsrp()?.let { SimSignal.fromNr(it, thresholds)?.level }

    private data class NrConfig(val loadedAt: Long, val thresholds: IntArray?)

    // Cache misses too. Older devices require loading the entire carrier bundle.
    private fun nrThresholds(subId: Int, rsrp: Int, level: Int): IntArray? {
        val now = SystemClock.elapsedRealtime()
        return nrConfigs.compute(subId) { _, cached ->
            if (cached != null && now - cached.loadedAt < NR_CONFIG_TTL_MS) return@compute cached
            val thresholds = loadNrThresholds(subId)
            val calibrated = SimSignal.fromNr(rsrp, thresholds)
            Log.i(TAG, "NR SS-RSRP dbm=$rsrp systemLevel=$level " +
                "displayLevel=${calibrated?.level ?: level} oplus=${thresholds != null}")
            NrConfig(now, thresholds)
        }?.thresholds
    }

    @SuppressLint("MissingPermission")
    @Suppress("DEPRECATION")
    private fun loadNrThresholds(subId: Int): IntArray? = runCatching {
        val manager = context.getSystemService(CarrierConfigManager::class.java)
        val config = if (Build.VERSION.SDK_INT >= 34) {
            manager.getConfigForSubId(subId, NR_PARAMETERS, NR_THRESHOLDS_OPLUS)
        } else {
            manager.getConfigForSubId(subId)
        }
        // Combined SS-RSRP/RSRQ/SINR rules must keep the system's result.
        SimSignal.nrThresholds(config?.getInt(NR_PARAMETERS), config?.getIntArray(NR_THRESHOLDS_OPLUS))
    }.getOrNull()

    @SuppressLint("MissingPermission")
    private fun checkImsRegistered(subId: Int, inService: Boolean): Boolean {
        if (!inService) return false
        imsRegisteredCache[subId]?.let { cached ->
            if (cached) everImsRegisteredSubIds.add(subId)
            return cached
        }

        return runCatching {
            val imsMgr = context.getSystemService(ImsManager::class.java)
            val mmTel: ImsMmTelManager = imsMgr?.getImsMmTelManager(subId) ?: return false
            // Query AOSP 2-arg ImsMmTelManager.isAvailable(int capability, int imsRegTech) across LTE(0), IWLAN(1), NR(3)
            val isAvail = mmTel.javaClass.getDeclaredMethod(
                "isAvailable",
                Int::class.javaPrimitiveType,
                Int::class.javaPrimitiveType
            ).apply { isAccessible = true }

            val voiceCap = 1 // MmTelFeature.MmTelCapabilities.CAPABILITY_TYPE_VOICE
            val techs = intArrayOf(0 /* REGISTRATION_TECH_LTE */, 3 /* REGISTRATION_TECH_NR */, 1 /* REGISTRATION_TECH_IWLAN */)
            val ok = techs.any { tech -> (isAvail.invoke(mmTel, voiceCap, tech) as? Boolean) == true }
            if (ok) everImsRegisteredSubIds.add(subId)
            ok
        }.getOrDefault(false)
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
        private const val SIGNAL_DEBOUNCE_INTERVAL_MS = 15_000L
        private const val NR_CONFIG_TTL_MS = 60_000L
        private const val NR_PARAMETERS = "parameters_use_for_5g_nr_signal_bar_int"
        private const val NR_THRESHOLDS_OPLUS = "5g_nr_ssrsrp_thresholds_int_array_oplus"

        internal fun isSimRadioHealthy(
            inService: Boolean,
            volteRegistered: Boolean,
            everHadVolte: Boolean,
            hasCsVoiceOrRoamingReg: Boolean
        ): Boolean {
            if (!inService) return false
            if (volteRegistered) return true
            if (everHadVolte && !hasCsVoiceOrRoamingReg) return false
            return true
        }

        /**
         * Resolves the true registered radio technology for both SIM1 and SIM2 even when the gateway is
         * connected to Wi-Fi (where `dataNetworkType` becomes `NETWORK_TYPE_UNKNOWN`) or on the secondary non-data SIM.
         */
        internal fun resolveBestNetworkType(
            dataNetType: Int,
            voiceNetType: Int,
            regTechs: List<Int>
        ): Int {
            if (dataNetType != TelephonyManager.NETWORK_TYPE_UNKNOWN) {
                return dataNetType
            }
            if (TelephonyManager.NETWORK_TYPE_NR in regTechs) return TelephonyManager.NETWORK_TYPE_NR
            if (TelephonyManager.NETWORK_TYPE_LTE in regTechs) return TelephonyManager.NETWORK_TYPE_LTE
            if (TelephonyManager.NETWORK_TYPE_IWLAN in regTechs) return TelephonyManager.NETWORK_TYPE_IWLAN
            if (voiceNetType != TelephonyManager.NETWORK_TYPE_UNKNOWN) {
                return voiceNetType
            }
            return regTechs.firstOrNull { it != TelephonyManager.NETWORK_TYPE_UNKNOWN }
                ?: TelephonyManager.NETWORK_TYPE_UNKNOWN
        }
    }
}
