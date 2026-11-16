package com.cellbridge.agent.telecom

import android.telecom.Call
import android.telecom.DisconnectCause
import android.telecom.InCallService
import android.telecom.VideoProfile
import android.util.Log
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

interface CallLifecycleObserver {
    fun onInboundCallRinging(
        callId: String,
        subId: Int,
        slotIndex: Int,
        simLabel: String,
        callerNumber: String,
        callerName: String
    )

    fun onCallStateChanged(
        callId: String,
        telecomState: Int,
        subId: Int,
        slotIndex: Int,
        simLabel: String,
        remoteNumber: String
    )

    fun onCallDisconnected(
        callId: String,
        disconnectCode: Int,
        reasonDetail: String,
        wasActive: Boolean
    )
}

/**
 * Non-UI Companion InCallService bound automatically by TelecomManager via CONTROL_INCALL_EXPERIENCE.
 * Keeps native system dialer untouched while enabling remote answer, hangup, and DTMF control.
 */
class BridgeInCallService : InCallService() {

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private lateinit var simController: DualSimTelecomController

    override fun onCreate() {
        super.onCreate()
        simController = DualSimTelecomController(this)
        activeInstance = this
        Log.i(TAG, "BridgeInCallService bound")
    }

    override fun onDestroy() {
        if (activeInstance === this) {
            activeInstance = null
        }
        super.onDestroy()
    }

    override fun onCallAdded(call: Call) {
        super.onCallAdded(call)
        val details = call.details
        val remoteNumber = details?.handle?.schemeSpecificPart.orEmpty().ifBlank { "Unknown" }
        val callerName = details?.callerDisplayName.orEmpty()
        val simMeta = simController.resolveSimForHandle(details?.accountHandle)
        val subId = simMeta?.subId ?: -1
        val slotIndex = simMeta?.slotIndex ?: 0
        val simLabel = simMeta?.simLabel ?: "SIM1"

        val currentState = details?.state ?: Call.STATE_NEW
        val isIncoming = details?.callDirection == Call.Details.DIRECTION_INCOMING ||
            currentState == Call.STATE_RINGING

        val callId = if (!isIncoming && pendingOutboundCallId != null) {
            val assigned = pendingOutboundCallId!!
            pendingOutboundCallId = null
            assigned
        } else {
            UUID.randomUUID().toString()
        }

        val entry = TrackedCall(
            callId = callId,
            call = call,
            subId = subId,
            slotIndex = slotIndex,
            simLabel = simLabel,
            remoteNumber = remoteNumber,
            wasActive = currentState == Call.STATE_ACTIVE
        )

        val callback = object : Call.Callback() {
            override fun onStateChanged(call: Call, state: Int) {
                handleTelecomStateChange(entry, state)
            }
        }
        entry.callback = callback
        callById[callId] = entry
        call.registerCallback(callback)

        Log.i(TAG, "onCallAdded callId=$callId incoming=$isIncoming state=$currentState remote=$remoteNumber sim=$simLabel")
        if (currentState == Call.STATE_RINGING) {
            // Keep handset ringing without answering until iOS sends call.answer.
            observer?.onInboundCallRinging(callId, subId, slotIndex, simLabel, remoteNumber, callerName)
        } else {
            handleTelecomStateChange(entry, currentState)
        }
    }

    override fun onCallRemoved(call: Call) {
        super.onCallRemoved(call)
        val entry = callById.values.firstOrNull { it.call === call } ?: return
        callById.remove(entry.callId)
        entry.callback?.let { call.unregisterCallback(it) }

        val cause = call.details?.disconnectCause
        val code = cause?.code ?: DisconnectCause.UNKNOWN
        val detail = cause?.reason.orEmpty()
        observer?.onCallDisconnected(entry.callId, code, detail, entry.wasActive)
    }

    private fun handleTelecomStateChange(entry: TrackedCall, state: Int) {
        if (state == Call.STATE_ACTIVE) {
            entry.wasActive = true
        }
        observer?.onCallStateChanged(
            callId = entry.callId,
            telecomState = state,
            subId = entry.subId,
            slotIndex = entry.slotIndex,
            simLabel = entry.simLabel,
            remoteNumber = entry.remoteNumber
        )
    }

    private class TrackedCall(
        val callId: String,
        val call: Call,
        val subId: Int,
        val slotIndex: Int,
        val simLabel: String,
        val remoteNumber: String,
        @Volatile var wasActive: Boolean,
        var callback: Call.Callback? = null
    )

    companion object {
        private const val TAG = "BridgeInCallService"
        private val callById = ConcurrentHashMap<String, TrackedCall>()

        @Volatile
        private var activeInstance: BridgeInCallService? = null

        @Volatile
        var observer: CallLifecycleObserver? = null

        @Volatile
        var pendingOutboundCallId: String? = null

        fun answerCall(callId: String): Boolean {
            val entry = callById[callId] ?: callById.values.firstOrNull { it.call.details?.state == Call.STATE_RINGING }
                ?: return false
            return runCatching {
                entry.call.answer(VideoProfile.STATE_AUDIO_ONLY)
                Log.i(TAG, "Answered cellular call $callId (STATE_AUDIO_ONLY)")
                true
            }.getOrDefault(false)
        }

        fun rejectOrHangup(callId: String): Boolean {
            val entry = callById[callId] ?: callById.values.firstOrNull() ?: return false
            return runCatching {
                if (entry.call.details?.state == Call.STATE_RINGING) {
                    entry.call.reject(false, null)
                } else {
                    entry.call.disconnect()
                }
                true
            }.getOrDefault(false)
        }

        fun playDtmf(callId: String, digit: Char, durationMs: Long = 160L): Boolean {
            val entry = callById[callId] ?: callById.values.firstOrNull { it.call.details?.state == Call.STATE_ACTIVE }
                ?: return false
            val svc = activeInstance ?: return false
            return runCatching {
                entry.call.playDtmfTone(digit)
                svc.scope.launch {
                    delay(durationMs.coerceIn(80L, 1000L))
                    runCatching { entry.call.stopDtmfTone() }
                }
                true
            }.getOrDefault(false)
        }
    }
}
