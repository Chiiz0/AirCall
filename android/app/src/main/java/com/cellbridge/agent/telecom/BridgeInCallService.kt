package com.cellbridge.agent.telecom

import android.telecom.Call
import android.telecom.DisconnectCause
import android.telecom.InCallService
import android.telecom.TelecomManager
import android.telecom.VideoProfile
import android.util.Log
import com.cellbridge.agent.service.BridgeForegroundService
import com.cellbridge.agent.shield.CallShieldEngine
import com.cellbridge.agent.shield.CallShieldHub
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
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
open class BridgeInCallService : InCallService() {

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private lateinit var simController: DualSimTelecomController

    override fun onCreate() {
        super.onCreate()
        BridgeForegroundService.ensureRunning(applicationContext)
        simController = DualSimTelecomController(this)
        if (this is HeadlessInCallService || activeInstance == null) {
            activeInstance = this
        }
        Log.i(TAG, "${javaClass.simpleName} bound (headlessDefaultDialer=${HeadlessDialerController.isCellBridgeDefaultDialer(this)})")
    }

    override fun onDestroy() {
        if (activeInstance === this) {
            activeInstance = null
        }
        scope.cancel()
        super.onDestroy()
    }

    override fun onCallAdded(call: Call) {
        super.onCallAdded(call)
        // When CellBridge holds ROLE_DIALER, Telecom binds both HeadlessInCallService (UI=true) and
        // BridgeInCallService (UI=false). Let HeadlessInCallService exclusively own call events!
        if (this !is HeadlessInCallService && HeadlessDialerController.isCellBridgeDefaultDialer(this)) {
            return
        }
        val details = call.details
        if (details?.hasProperty(Call.Details.PROPERTY_SELF_MANAGED) == true) {
            Log.i(TAG, "Ignoring self-managed third-party VoIP call (${details.accountHandle?.componentName})")
            return
        }
        val remoteNumber = details?.handle?.schemeSpecificPart.orEmpty().ifBlank { "Unknown" }
        val callerName = details?.callerDisplayName.orEmpty()
        val simMeta = simController.resolveSimForHandle(details?.accountHandle)
        val subId = simMeta?.subId ?: -1
        val slotIndex = simMeta?.slotIndex ?: 0
        val simLabel = simMeta?.simLabel ?: "SIM1"

        val currentState = details?.state ?: Call.STATE_NEW
        val isIncoming = details?.callDirection == Call.Details.DIRECTION_INCOMING ||
            currentState == Call.STATE_RINGING

        if (isIncoming) {
            val rawCaller = details?.handle?.schemeSpecificPart.orEmpty()
            if (CallShieldEngine.wasRecentlyIntercepted(slotIndex, rawCaller)) {
                runCatching { call.reject(false, null) }
                return
            }
            // Fallback gate when AOSP ROLE_CALL_SCREENING is not yet held (e.g. non-root setup):
            if (!CallShieldEngine.isCallScreeningRoleHeld(this)) {
                val decision = CallShieldEngine.evaluateIncomingCall(
                    context = applicationContext,
                    slotIndex = slotIndex,
                    subId = subId,
                    rawCaller = rawCaller
                )
                if (decision.blocked) {
                    Log.i(TAG, "InCallService fallback shield rejected [$simLabel] caller=$rawCaller rule=${decision.rule}")
                    runCatching { call.reject(false, null) }
                    val intercepted = CallShieldEngine.markAndBuildInterceptEntry(
                        slotIndex = slotIndex,
                        subId = subId,
                        simLabel = simLabel,
                        rawCaller = rawCaller,
                        rule = decision.rule,
                        detail = decision.detail
                    )
                    CallShieldHub.emitInterceptedCall(intercepted)
                    return
                }
            }
            if (this is HeadlessInCallService) {
                runCatching { getSystemService(TelecomManager::class.java)?.silenceRinger() }
            }
        }

        val outboundId = if (isIncoming) null else {
            val extras = details?.intentExtras
            val marker = extras?.getString(EXTRA_BRIDGE_CALL_ID)
                ?: extras?.getBundle(TelecomManager.EXTRA_OUTGOING_CALL_EXTRAS)?.getString(EXTRA_BRIDGE_CALL_ID)
            consumeMatchingPendingOutboundCallId(remoteNumber, marker = marker)
        }
        val callId = outboundId ?: UUID.randomUUID().toString()

        val entry = TrackedCall(
            callId = callId,
            call = call,
            subId = subId,
            slotIndex = slotIndex,
            simLabel = simLabel,
            remoteNumber = remoteNumber,
            callerName = callerName,
            isIncoming = isIncoming,
            bridgedOutgoing = outboundId != null,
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
        handleTelecomStateChange(entry, currentState)
    }

    override fun onCallRemoved(call: Call) {
        super.onCallRemoved(call)
        val entry = callById.values.firstOrNull { it.call === call } ?: return
        if (!callById.remove(entry.callId, entry)) return
        entry.callback?.let { call.unregisterCallback(it) }

        val cause = call.details?.disconnectCause
        val code = cause?.code ?: DisconnectCause.UNKNOWN
        val detail = cause?.reason.orEmpty()
        observer?.onCallDisconnected(entry.callId, code, detail, entry.wasActive)
    }

    private fun handleTelecomStateChange(entry: TrackedCall, state: Int) {
        if (state == Call.STATE_RINGING && entry.isIncoming) {
            synchronized(entry) {
                if (!entry.inboundRingingDispatched) {
                    entry.inboundRingingDispatched = true
                    // Keep handset ringing without answering until iOS sends call.answer.
                    observer?.onInboundCallRinging(
                        entry.callId,
                        entry.subId,
                        entry.slotIndex,
                        entry.simLabel,
                        entry.remoteNumber,
                        entry.callerName
                    )
                }
            }
            return
        }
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
        val callerName: String,
        val isIncoming: Boolean,
        val bridgedOutgoing: Boolean,
        @Volatile var wasActive: Boolean,
        @Volatile var inboundRingingDispatched: Boolean = false,
        val dtmfMutex: Mutex = Mutex(),
        var callback: Call.Callback? = null
    )

    companion object {
        private const val TAG = "BridgeInCallService"
        private const val PENDING_OUTBOUND_TTL_MS = 15_000L
        internal const val EXTRA_BRIDGE_CALL_ID = "com.cellbridge.agent.extra.CALL_ID"
        private val callById = ConcurrentHashMap<String, TrackedCall>()

        private data class PendingOutbound(
            val callId: String,
            val calleeDigits: String,
            val createdAtMs: Long
        )

        @Volatile
        private var activeInstance: BridgeInCallService? = null

        @Volatile
        var observer: CallLifecycleObserver? = null

        private var pendingOutbound: PendingOutbound? = null

        @Synchronized
        fun registerPendingOutboundCall(callId: String, calleeNumber: String): Boolean {
            if (callId.isBlank() || hasPendingOutboundCall()) return false
            val digits = calleeNumber.filter { it.isDigit() }
            pendingOutbound = PendingOutbound(callId, digits, System.currentTimeMillis())
            return true
        }

        @Synchronized
        fun clearPendingOutboundCall(callId: String? = null) {
            val cur = pendingOutbound ?: return
            if (callId == null || cur.callId == callId) {
                pendingOutbound = null
            }
        }

        @Synchronized
        internal fun hasPendingOutboundCall(nowMs: Long = System.currentTimeMillis()): Boolean {
            val cur = pendingOutbound ?: return false
            if (nowMs - cur.createdAtMs in 0..PENDING_OUTBOUND_TTL_MS) return true
            pendingOutbound = null
            return false
        }

        @Synchronized
        internal fun consumeMatchingPendingOutboundCallId(
            observedRemoteNumber: String,
            nowMs: Long = System.currentTimeMillis(),
            marker: String? = null
        ): String? {
            if (!hasPendingOutboundCall(nowMs)) return null
            val cur = pendingOutbound ?: return null
            // Intent extras are untrusted. A marker can only confirm our outstanding
            // request. Some OEMs omit extras and initially hide the outgoing handle.
            if (marker != null && marker != cur.callId) return null
            val obsDigits = observedRemoteNumber.filter { it.isDigit() }
            val matches = marker != null || obsDigits.isEmpty() || obsDigits == cur.calleeDigits ||
                (minOf(obsDigits.length, cur.calleeDigits.length) >= 7 &&
                    (obsDigits.endsWith(cur.calleeDigits) || cur.calleeDigits.endsWith(obsDigits)))
            if (!matches) return null
            pendingOutbound = null
            return cur.callId
        }

        fun hasActiveCalls(): Boolean = callById.isNotEmpty()

        fun isBridgedOutgoing(callId: String): Boolean = callById[callId]?.bridgedOutgoing == true

        fun isCallAlive(callId: String): Boolean {
            val c = callById[callId] ?: return false
            val st = c.call.details?.state
            return st != Call.STATE_DISCONNECTED && st != Call.STATE_DISCONNECTING
        }

        fun activeOutgoingCallId(): String? {
            return callById.values.firstOrNull { !it.isIncoming }?.callId
        }

        internal fun resolveTargetKey(targetCallId: String, availableKeys: Collection<String>): String? =
            targetCallId.takeIf { it.isNotBlank() && it in availableKeys }

        private fun resolveTrackedCall(callId: String): TrackedCall? =
            resolveTargetKey(callId, callById.keys)?.let { callById[it] }

        fun setCallHold(callId: String, onHold: Boolean): Boolean {
            val entry = resolveTrackedCall(callId) ?: return false
            val expected = if (onHold) Call.STATE_ACTIVE else Call.STATE_HOLDING
            if (entry.call.details?.state != expected) return false
            return runCatching {
                if (onHold) {
                    entry.call.hold()
                } else {
                    entry.call.unhold()
                }
                true
            }.getOrDefault(false)
        }

        fun answerCall(callId: String): Boolean {
            val entry = resolveTrackedCall(callId) ?: return false
            if (!entry.isIncoming || entry.call.details?.state != Call.STATE_RINGING) return false
            return runCatching {
                entry.call.answer(VideoProfile.STATE_AUDIO_ONLY)
                Log.i(TAG, "Answered cellular call $callId (STATE_AUDIO_ONLY)")
                true
            }.getOrDefault(false)
        }

        fun rejectOrHangup(callId: String): Boolean {
            val entry = resolveTrackedCall(callId) ?: return false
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
            val entry = resolveTrackedCall(callId) ?: return false
            if (entry.call.details?.state != Call.STATE_ACTIVE) return false
            val svc = activeInstance ?: return false
            val clampedMs = durationMs.coerceIn(80L, 1000L)
            svc.scope.launch {
                entry.dtmfMutex.withLock {
                    if (callById[callId] !== entry || entry.call.details?.state != Call.STATE_ACTIVE) return@withLock
                    runCatching {
                        entry.call.playDtmfTone(digit)
                        delay(clampedMs)
                    }
                    runCatching { entry.call.stopDtmfTone() }
                    delay(40L) // Inter-digit pause for carrier IVR decoders
                }
            }
            return true
        }
    }
}
