package com.cellbridge.agent.telecom

import android.telecom.Call
import android.telecom.DisconnectCause
import android.telecom.InCallService
import android.telecom.TelecomManager
import android.telecom.VideoProfile
import android.util.Log
import com.cellbridge.agent.config.QuietGatewaySettings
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

    fun onDisconnecting(callId: String)

    fun onCallDisconnected(
        callId: String,
        disconnectCode: Int,
        reasonDetail: String,
        wasActive: Boolean
    )
}

/** A ringing callback can precede startup of the gateway's signalling FIFO. */
internal class IncomingDispatch {
    private var delivered = false

    fun deliver(ringing: Boolean, send: (() -> Unit)?) {
        if (!ringing || delivered || send == null) return
        send()
        delivered = true
    }
}

internal data class TelecomOwnership(
    val pending: Boolean,
    val tracked: Boolean,
    val remote: Boolean
) {
    fun deferMute(dedicated: Boolean) = pending || remote || (dedicated && tracked)

    // A timed-out pending dial can still be in Telecom without a matching
    // onCallAdded. Never infer an idle modem from the missing entry alone.
    fun canRetire(inCall: Boolean?, disconnected: Boolean) =
        !pending && inCall == false && (!tracked || disconnected)
}

/**
 * Non-UI Companion InCallService bound automatically by TelecomManager via CONTROL_INCALL_EXPERIENCE.
 * Keeps native system dialer untouched while enabling remote answer, hangup, and DTMF control.
 */
open class BridgeInCallService : InCallService() {

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private lateinit var simController: DualSimTelecomController
    private val quietSettings by lazy { QuietGatewaySettings(this) }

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

        // Dedicated gateways have no local answer path. Arm before screening,
        // rejection or a caller cancelling while iOS is still ringing.
        val disconnectNotification = DisconnectNotification()
        disconnectNotification.arm(this, quietSettings, call)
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
        }

        val extras = details?.intentExtras
        val marker = extras?.getString(EXTRA_BRIDGE_CALL_ID)
            ?: extras?.getBundle(TelecomManager.EXTRA_OUTGOING_CALL_EXTRAS)?.getString(EXTRA_BRIDGE_CALL_ID)
        // Publish the tracked call in the same critical section as consuming
        // the pending dial. A racing remote hangup must always see one owner.
        val entry = synchronized(Companion) {
            val outboundId = if (isIncoming) null else
                consumeMatchingPendingOutboundCallId(remoteNumber, marker = marker)
            TrackedCall(
                callId = outboundId ?: UUID.randomUUID().toString(),
                call = call,
                disconnectNotification = disconnectNotification,
                subId = subId,
                slotIndex = slotIndex,
                simLabel = simLabel,
                remoteNumber = remoteNumber,
                callerName = callerName,
                isIncoming = isIncoming,
                bridgedOutgoing = outboundId != null,
                wasActive = currentState == Call.STATE_ACTIVE
            ).also { callById[it.callId] = it }
        }

        val callback = object : Call.Callback() {
            override fun onStateChanged(call: Call, state: Int) {
                handleTelecomStateChange(entry, state)
            }

            override fun onDetailsChanged(call: Call, details: Call.Details) {
                entry.disconnectNotification.observe(details)
            }
        }
        entry.callback = callback
        call.registerCallback(callback)

        Log.i(TAG, "onCallAdded callId=${entry.callId} incoming=$isIncoming state=$currentState remote=$remoteNumber sim=$simLabel")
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
        if (callById[entry.callId] !== entry) return
        if (state == Call.STATE_DISCONNECTING || state == Call.STATE_DISCONNECTED) {
            observer?.onDisconnecting(entry.callId)
        } else {
            // Some modems first deliver NEW without a usable phone account.
            entry.disconnectNotification.arm(this, quietSettings, entry.call)
        }
        if (state == Call.STATE_RINGING && entry.isIncoming) {
            if (callById[entry.callId] !== entry || !entry.canAnswer) return
            if (callById.size == 1 && (this is HeadlessInCallService || quietSettings.enabled)) {
                runCatching { getSystemService(TelecomManager::class.java)?.silenceRinger() }
                    .onFailure { Log.w(TAG, "Unable to silence incoming ringtone", it) }
            }
            entry.dispatchRinging(observer)
            return
        }
        if (state == Call.STATE_ACTIVE) {
            if (!entry.wasActive && entry.backgroundAnswer != null) {
                Log.i(TAG, "Gateway background answer reached ACTIVE")
            }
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
        val disconnectNotification: DisconnectNotification,
        val subId: Int,
        val slotIndex: Int,
        val simLabel: String,
        val remoteNumber: String,
        val callerName: String,
        val isIncoming: Boolean,
        val bridgedOutgoing: Boolean,
        @Volatile var wasActive: Boolean,
        @Volatile var answerSubmitted: Boolean = false,
        @Volatile var backgroundAnswer: BackgroundAnswer? = null,
        val dtmfMutex: Mutex = Mutex(),
        var callback: Call.Callback? = null
    ) {
        // Only a successful remote answer may take ownership of an incoming call.
        // Keep this on the Telecom call through HOLD and late ACTIVE after cancellation.
        val remotelyBridged: Boolean get() = bridgedOutgoing || answerSubmitted
        val canAnswer: Boolean
            get() = isIncoming && !wasActive && !answerSubmitted && call.details?.state == Call.STATE_RINGING

        private val ringing = IncomingDispatch()

        fun dispatchRinging(target: CallLifecycleObserver?) {
            ringing.deliver(canAnswer && callById[callId] === this, target?.let {
                { it.onInboundCallRinging(callId, subId, slotIndex, simLabel, remoteNumber, callerName) }
            })
        }
    }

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
        private var observer: CallLifecycleObserver? = null

        // Both service lifecycle methods and Telecom callbacks run on main.
        internal fun attachObserver(target: CallLifecycleObserver) {
            observer = target
            callById.values.forEach { it.dispatchRinging(target) }
        }

        internal fun detachObserver(target: CallLifecycleObserver) {
            if (observer === target) observer = null
        }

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
        internal fun ownership(callId: String): TelecomOwnership {
            val tracked = callById[callId]
            return TelecomOwnership(
                pending = hasPendingOutboundCall() && pendingOutbound?.callId == callId,
                tracked = tracked != null,
                remote = tracked?.remotelyBridged == true
            )
        }

        // Called on main only, serialized with onCallAdded/onCallRemoved. A lost
        // removal callback must not leave a tombstone blocking every future dial.
        internal fun retireIfIdle(callId: String, inCall: Boolean?): Boolean {
            val entry = callById[callId]
            val disconnected = entry?.call?.details?.state == Call.STATE_DISCONNECTED
            if (!ownership(callId).canRetire(inCall, disconnected)) return false
            if (entry != null && callById.remove(callId, entry)) {
                entry.callback?.let { entry.call.unregisterCallback(it) }
            }
            return true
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

        internal fun isOnlyRemoteCall(callId: String): Boolean =
            callById.size == 1 && isRemotelyBridged(callId) && isCallAlive(callId)

        internal fun isTracked(callId: String): Boolean = resolveTrackedCall(callId) != null

        fun isBridgedOutgoing(callId: String): Boolean = resolveTrackedCall(callId)?.bridgedOutgoing == true

        internal fun isRemotelyBridged(callId: String): Boolean = resolveTrackedCall(callId)?.remotelyBridged == true

        internal fun isIncomingRinging(callId: String): Boolean = resolveTrackedCall(callId)?.canAnswer == true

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

        private fun useBackgroundAnswer(entry: TrackedCall): Boolean {
            val service = activeInstance ?: return false
            val details = entry.call.details ?: return false
            return runCatching {
                BackgroundAnswer.eligible(
                    DisconnectNotification.supportedCall(service, service.quietSettings, details),
                    callById.size == 1 && !hasPendingOutboundCall(), details.videoState, details.state
                ) && TelecomBackgroundAudio.available
            }.getOrDefault(false)
        }

        fun answerCall(callId: String): Boolean {
            val entry = resolveTrackedCall(callId) ?: return false
            if (!entry.canAnswer || callById[callId] !== entry) return false
            val background = useBackgroundAnswer(entry)
            if (!entry.canAnswer || callById[callId] !== entry) return false
            // Publish ownership before Binder can deliver a fast state change.
            if (background) entry.backgroundAnswer = BackgroundAnswer()
            entry.answerSubmitted = true
            try {
                if (background) TelecomBackgroundAudio.enter(entry.call)
                else entry.call.answer(VideoProfile.STATE_AUDIO_ONLY)
            } catch (e: Exception) {
                entry.answerSubmitted = false
                entry.backgroundAnswer = null
                Log.w(TAG, "Telecom answer failed background=$background", e)
                return false
            }
            Log.i(TAG, "Submitted cellular answer background=$background")
            return true
        }

        internal fun hasBackgroundAnswer(callId: String) = callById[callId]?.backgroundAnswer != null

        internal fun advanceBackgroundAnswer(
            callId: String, check: BackgroundAnswer.Check, protect: () -> Boolean, afterFirstExit: () -> Unit
        ): Boolean {
            val entry = callById[callId] ?: return true
            val answer = entry.backgroundAnswer ?: return true
            return answer.advance(check, liveState = {
                if (callById[callId] === entry && !entry.wasActive && entry.answerSubmitted)
                    entry.call.details?.state else null
            }, protect = protect, afterFirstExit = afterFirstExit, exit = {
                TelecomBackgroundAudio.promote(entry.call)
                Log.i(TAG, "Gateway AUDIO_PROCESSING -> ACTIVE requested check=$check")
            })
        }

        internal fun rejectRinging(callId: String): Boolean {
            val entry = resolveTrackedCall(callId) ?: return false
            if (!entry.canAnswer || callById[callId] !== entry) return false
            return runCatching { entry.call.reject(false, null) }.isSuccess
        }

        fun rejectOrHangup(callId: String): Boolean {
            val entry = resolveTrackedCall(callId) ?: return false
            // Telecom can still report RINGING after answer(). A reject may then be
            // ignored. A handset answer, on the other hand, must never be disconnected.
            if (!entry.remotelyBridged) return rejectRinging(callId)
            return runCatching { entry.call.disconnect() }.isSuccess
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
