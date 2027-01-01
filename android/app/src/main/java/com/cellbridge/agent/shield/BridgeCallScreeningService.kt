package com.cellbridge.agent.shield

import android.os.Handler
import android.os.Looper
import android.telecom.Call
import android.telecom.CallScreeningService
import android.util.Log
import com.cellbridge.agent.service.BridgeForegroundService
import com.cellbridge.agent.telecom.DualSimTelecomController
import java.util.concurrent.Executors

/**
 * Standard AOSP Android 13+ System-Level CallScreeningService (`ROLE_CALL_SCREENING`).
 * Intercepts unwanted or roaming calls directly inside TelecomManager across all Android brands
 * (Pixel, OnePlus/ColorOS, Xiaomi HyperOS, Samsung OneUI, vivo, Honor, LineageOS) BEFORE ringing
 * any InCallService, waking the screen, or dispatching iOS PushKit VoIP wakes.
 *
 * Plan C Enhancement: For unknown stranger callers that pass local on-device rules, performs a
 * non-blocking <=240ms WebSocket Cloud Spam Intelligence lookup against `cellbridge-server`
 * (Federated OEM marks + Cron Remote Feeds + Pluggable Webhook), failing open cleanly on timeout.
 */
class BridgeCallScreeningService : CallScreeningService() {

    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onScreenCall(callDetails: Call.Details) {
        BridgeForegroundService.ensureRunning(applicationContext)

        if (callDetails.callDirection != Call.Details.DIRECTION_INCOMING ||
            callDetails.hasProperty(Call.Details.PROPERTY_SELF_MANAGED)
        ) {
            respondToCall(callDetails, CallResponse.Builder().build())
            return
        }

        val callerNumber = callDetails.handle?.schemeSpecificPart.orEmpty()
        val simController = DualSimTelecomController(this)
        val simMeta = simController.resolveSimForHandle(callDetails.accountHandle)
        val subId = simMeta?.subId ?: -1
        val slotIndex = simMeta?.slotIndex ?: 0
        val simLabel = simMeta?.simLabel ?: "SIM${slotIndex + 1}"

        val eval = CallShieldEngine.evaluateIncomingCallDetailed(
            context = applicationContext,
            slotIndex = slotIndex,
            subId = subId,
            rawCaller = callerNumber
        )

        if (eval.decision.blocked) {
            blockAndReport(callDetails, slotIndex, subId, simLabel, callerNumber, eval.decision)
            return
        }

        if (!eval.eligibleForCloudLookup || !BridgeForegroundService.canPerformCloudLookup()) {
            allowCall(callDetails)
            return
        }

        // Asynchronous <=240ms Cloud Spam Intelligence lookup off the main Looper
        screeningExecutor.execute {
            val cloudDec = runCatching {
                BridgeForegroundService.queryCloudSpamLookup(
                    callerNumber = callerNumber,
                    slotIndex = slotIndex,
                    subId = subId,
                    timeoutMs = CLOUD_LOOKUP_TIMEOUT_MS
                )
            }.getOrNull()

            mainHandler.post {
                if (cloudDec != null && cloudDec.blocked) {
                    Log.i(TAG, "Cloud Spam Intel intercepted [$simLabel] caller=$callerNumber rule=${cloudDec.rule}")
                    blockAndReport(callDetails, slotIndex, subId, simLabel, callerNumber, cloudDec)
                } else {
                    allowCall(callDetails)
                }
            }
        }
    }

    private fun allowCall(callDetails: Call.Details) {
        runCatching {
            respondToCall(
                callDetails,
                CallResponse.Builder()
                    .setDisallowCall(false)
                    .setRejectCall(false)
                    .build()
            )
        }
    }

    private fun blockAndReport(
        callDetails: Call.Details,
        slotIndex: Int,
        subId: Int,
        simLabel: String,
        callerNumber: String,
        decision: ShieldDecision
    ) {
        Log.i(TAG, "AOSP CallScreening intercepted [$simLabel] caller=$callerNumber rule=${decision.rule}")
        runCatching {
            respondToCall(
                callDetails,
                CallResponse.Builder()
                    .setDisallowCall(true)
                    .setRejectCall(true)
                    .setSkipCallLog(false)
                    .setSkipNotification(true)
                    .build()
            )
        }
        val entry = CallShieldEngine.markAndBuildInterceptEntry(
            slotIndex = slotIndex,
            subId = subId,
            simLabel = simLabel,
            rawCaller = callerNumber,
            rule = decision.rule,
            detail = decision.detail
        )
        CallShieldHub.emitInterceptedCall(entry)
    }

    companion object {
        private const val TAG = "BridgeCallScreening"
        private const val CLOUD_LOOKUP_TIMEOUT_MS = 240L

        private val screeningExecutor = Executors.newCachedThreadPool { r ->
            Thread(r, "CellBridge-CloudScreening").apply { isDaemon = true }
        }
    }
}
