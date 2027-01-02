package com.cellbridge.agent.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.AudioManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.telecom.Call
import android.telecom.DisconnectCause
import android.telecom.TelecomManager
import android.util.Log
import androidx.core.app.NotificationCompat
import com.cellbridge.agent.R
import com.cellbridge.agent.audio.AdaptiveCallAudioEngine
import com.cellbridge.agent.config.GatewayConfig
import com.cellbridge.agent.config.QuietGatewaySettings
import com.cellbridge.agent.hardware.DeviceProfile
import com.cellbridge.agent.hardware.HardwareGuardian
import com.cellbridge.agent.hardware.SimStateMonitor
import com.cellbridge.agent.proto.v1.AudioEngineTelemetry
import com.cellbridge.agent.proto.v1.CallHangup
import com.cellbridge.agent.proto.v1.CallInboundRinging
import com.cellbridge.agent.proto.v1.CallShieldPolicy
import com.cellbridge.agent.proto.v1.CallState
import com.cellbridge.agent.proto.v1.CallStateChanged
import com.cellbridge.agent.proto.v1.DeviceCommand
import com.cellbridge.agent.proto.v1.DeviceCommandResult
import com.cellbridge.agent.proto.v1.DeviceCommandType
import com.cellbridge.agent.proto.v1.Envelope
import com.cellbridge.agent.proto.v1.HangupReason
import com.cellbridge.agent.proto.v1.RtcSdp
import com.cellbridge.agent.proto.v1.SdpType
import com.cellbridge.agent.proto.v1.ShieldIntelEntry
import com.cellbridge.agent.proto.v1.ShieldIntelReport
import com.cellbridge.agent.proto.v1.ShieldLookupRequest
import com.cellbridge.agent.proto.v1.ShieldLookupResponse
import com.cellbridge.agent.proto.v1.SystemAlert
import com.cellbridge.agent.rtc.WebRtcBridgeEngine
import com.cellbridge.agent.shield.BlockedCallLogObserver
import com.cellbridge.agent.shield.CallShieldEngine
import com.cellbridge.agent.shield.CallShieldHub
import com.cellbridge.agent.shield.OemHarassmentSyncBridge
import com.cellbridge.agent.shield.ShieldDecision
import com.cellbridge.agent.signaling.SignalingClient
import com.cellbridge.agent.sms.DualSimSmsSender
import com.cellbridge.agent.sms.GatewaySmsReads
import com.cellbridge.agent.sms.SmsContentObserver
import com.cellbridge.agent.sms.SmsDeliveryCallbacks
import com.cellbridge.agent.sms.SmsIngestHub
import com.cellbridge.agent.telecom.BackgroundAnswer
import com.cellbridge.agent.telecom.BridgeInCallService
import com.cellbridge.agent.telecom.CallLifecycleObserver
import com.cellbridge.agent.telecom.DualSimTelecomController
import com.cellbridge.agent.telecom.TelecomBackgroundAudio
import org.webrtc.SessionDescription
import java.util.UUID
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit

/** Keep only an explicitly unsent offer. A successful WebSocket enqueue must
 * never be replayed on a later reconnect (one PushKit notification per call). */
internal class CurrentRingingOffer(
    private val ringing: (String) -> Boolean,
    private val send: (CallInboundRinging) -> Boolean
) {
    private var unsent: CallInboundRinging? = null
    private var sentId: String? = null

    @Synchronized fun submit(offer: CallInboundRinging) {
        if (sentId == offer.callId || !ringing(offer.callId)) return
        if (send(offer)) {
            sentId = offer.callId
            unsent = null
        } else unsent = offer
    }

    @Synchronized fun reconnected() {
        val offer = unsent ?: return
        unsent = null
        submit(offer)
    }

    @Synchronized fun clear(id: String) {
        if (unsent?.callId == id) unsent = null
        if (sentId == id) sentId = null
    }
}

/**
 * Persistent unattended foreground service running on OnePlus 11 (PHB110).
 * Bridges TelecomManager calls, SM8550 digital audio, WebRTC Opus media, Dual-SIM SMS, and HardwareGuardian.
 */
class BridgeForegroundService : Service(), CallLifecycleObserver {

    private lateinit var config: GatewayConfig
    private lateinit var telecomController: DualSimTelecomController
    private lateinit var audioEngine: AdaptiveCallAudioEngine
    private lateinit var rtcEngine: WebRtcBridgeEngine
    private lateinit var smsObserver: SmsContentObserver
    private lateinit var blockedCallObserver: BlockedCallLogObserver
    private lateinit var oemHarassmentSync: OemHarassmentSyncBridge
    private lateinit var smsSender: DualSimSmsSender
    private lateinit var hardwareGuardian: HardwareGuardian
    private lateinit var simStateMonitor: SimStateMonitor
    private lateinit var signalingClient: SignalingClient

    private var callWakeLock: PowerManager.WakeLock? = null
    private val calls = BridgeCallHistory()
    private val ringingOffer = CurrentRingingOffer(
        ringing = { calls.owns(it) && BridgeInCallService.isIncomingRinging(it) },
        send = { offer -> signalingClient.sendEnvelope("call.inbound_ringing") { setCallInboundRinging(offer) } }
    )
    private val submissionLock = Any()
    private var stopping = false
    private val disconnectChecks = Handler(Looper.getMainLooper())
    private val activeBridgedCallId: String? get() = calls.activeId
    private val notificationState = GatewayNotificationState("Initializing ${DeviceProfile.displayModelLabel()} Gateway...")
    private val quietSettings by lazy { QuietGatewaySettings(this) }
    private val smsReads by lazy { GatewaySmsReads(applicationContext, quietSettings) }

    private val displayGuard by lazy { TelecomDisplayGuard(this, quietSettings) }

    override fun onCreate() {
        super.onCreate()
        instance = this
        config = GatewayConfig(this)
        startPersistentNotification()
        if (!quietSettings.serviceStarted()) Log.w(TAG, "Some dedicated gateway settings could not be applied")

        telecomController = DualSimTelecomController(this)
        audioEngine = drainingAudio?.also { drainingAudio = null } ?: AdaptiveCallAudioEngine(applicationContext)
        resetIdleAudioStateIfNoActiveCall()
        audioEngine.onMediaFailure = { id ->
            signalingClient.dispatchCallEvent {
                if (calls.owns(id)) {
                    BridgeInCallService.rejectRinging(id)
                    failMedia(id, "Unable to maintain isolated cellular audio")
                }
            }
        }
        smsSender = DualSimSmsSender(this)
        smsObserver = SmsContentObserver(this)
        blockedCallObserver = BlockedCallLogObserver(this)
        oemHarassmentSync = OemHarassmentSyncBridge(this) { pulledFromOem ->
            if (::signalingClient.isInitialized && signalingClient.isConnected) {
                CallShieldEngine.consumePendingOemSyncedPolicy(applicationContext)
                signalingClient.sendReliableControlEnvelope("shield.policy_update") {
                    setCallShieldPolicy(pulledFromOem)
                }
            }
        }

        signalingClient = SignalingClient(
            onSmsAccepted = smsReads::accepted,
            context = this,
            isCallActive = { activeBridgedCallId != null },
            onEnvelopeReceived = ::handleServerEnvelope,
            onConnectionChanged = { online ->
                updateNotificationStatus(if (online) "Connected to Relay Server" else "Reconnecting to Relay Server...")
                if (online && ::simStateMonitor.isInitialized) {
                    simStateMonitor.emitCurrentSnapshot()
                }
                if (online) {
                    ringingOffer.reconnected()
                    CallShieldEngine.consumePendingOemSyncedPolicy(applicationContext)?.let { pendingOem ->
                        signalingClient.sendReliableControlEnvelope("shield.policy_update") {
                            setCallShieldPolicy(pendingOem)
                        }
                    }
                }
            },
            onNetworkHandoff = {
                if (::rtcEngine.isInitialized) {
                    rtcEngine.triggerIceRestart()
                }
            }
        )

        rtcEngine = WebRtcBridgeEngine(
            context = this,
            audioEngine = audioEngine,
            onCallQuality = { sample ->
                // A stale sample is useless after reconnect. Never enqueue it for replay.
                if (activeBridgedCallId == sample.callId && signalingClient.isConnected) {
                    signalingClient.sendEnvelope("call.quality") { setCallQuality(sample) }
                }
            },
            onLocalIceCandidate = { _, ice ->
                signalingClient.sendEnvelope("rtc.ice") { setRtcIce(ice) }
            },
            onLocalSdpGenerated = { callId, desc, isIceRestart ->
                val protoType = when (desc.type) {
                    SessionDescription.Type.OFFER -> SdpType.SDP_TYPE_OFFER
                    SessionDescription.Type.ANSWER -> SdpType.SDP_TYPE_ANSWER
                    SessionDescription.Type.PRANSWER -> SdpType.SDP_TYPE_PRANSWER
                    else -> SdpType.SDP_TYPE_ROLLBACK
                }
                signalingClient.sendEnvelope("rtc.sdp") {
                    setRtcSdp(
                        RtcSdp.newBuilder()
                            .setCallId(callId)
                            .setSdpType(protoType)
                            .setSdp(desc.description)
                            .setIceRestart(isIceRestart)
                            .build()
                    )
                }
            }
        )

        hardwareGuardian = HardwareGuardian(
            context = this,
            onAlert = { alert ->
                signalingClient.sendEnvelope("system.alert") { setSystemAlert(alert) }
            },
            onTelemetryUpdated = { battery ->
                if (::simStateMonitor.isInitialized) {
                    simStateMonitor.emitCurrentSnapshot(battery)
                }
            },
            isCallActiveProvider = {
                activeBridgedCallId != null || BridgeInCallService.hasActiveCalls()
            }
        )

        simStateMonitor = SimStateMonitor(
            context = this,
            guardian = hardwareGuardian,
            audioTelemetryProvider = {
                AudioEngineTelemetry.newBuilder()
                    .setActiveStrategy(audioEngine.activeStrategyName)
                    .setSampleRateHz(audioEngine.activeSampleRateHz)
                    .setFrameMs(20)
                    .setAecDisabled(true)
                    .setCallAudioActive(audioEngine.isCallAudioActive)
                    .build()
            },
            onSyncReady = { sync ->
                signalingClient.sendEnvelope("sim.status_sync") { setSimStatusSync(sync) }
            }
        )

        CallShieldHub.onIntercepted = { entry ->
            signalingClient.ensureConnectedOrProbe()
            signalingClient.sendReliableControlEnvelope("call.intercepted") { setCallIntercepted(entry) }
        }
        SmsIngestHub.listener = { inbound ->
            signalingClient.ensureConnectedOrProbe()
            val localArrival = if (quietSettings.enabled) System.currentTimeMillis() else 0L
            signalingClient.sendReliableInboundSms(inbound, localArrival)
        }
        SmsDeliveryCallbacks.onResult = { result ->
            signalingClient.sendReliableControlEnvelope("sms.send_result") { setSmsSendResult(result) }
        }

        Thread {
            if (::oemHarassmentSync.isInitialized) {
                oemHarassmentSync.suppressSelfEcho(2_500L)
            }
            CallShieldEngine.ensureSystemCallScreeningRole(applicationContext)
            if (::oemHarassmentSync.isInitialized) {
                oemHarassmentSync.start()
            }
            displayGuard.checkAccess()
            if (quietSettings.enabled && quietSettings.hasCallVibration) {
                Log.i(TAG, "Gateway background answer API available=" + TelecomBackgroundAudio.available)
            }
            quietSettings.syncInbox()
        }.start()

        smsReads.resume()
        smsObserver.register()
        blockedCallObserver.register()
        hardwareGuardian.start()
        simStateMonitor.start()
        signalingClient.start()
        BridgeInCallService.attachObserver(this)
        audioEngine.waitingForRemoval()?.let(::checkRemovalLater)

        Log.i(TAG, "BridgeForegroundService fully started")
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_RELOAD_CONFIG && ::signalingClient.isInitialized) {
            signalingClient.reconnectWithLatestConfig()
        }
        return START_STICKY
    }

    override fun onDestroy() {
        synchronized(submissionLock) { stopping = true }
        val dedicated = quietSettings.enabled
        displayGuard.cancel()
        if (!quietSettings.serviceStopping()) Log.w(TAG, "Some dedicated gateway settings could not be restored")
        if (instance === this) {
            instance = null
        }
        BridgeInCallService.detachObserver(this)
        CallShieldHub.onIntercepted = null
        CallShieldHub.onMigratedPolicyReady = null
        SmsIngestHub.listener = null
        SmsDeliveryCallbacks.onResult = null

        smsObserver.unregister()
        smsReads.close()
        blockedCallObserver.unregister()
        if (::oemHarassmentSync.isInitialized) {
            oemHarassmentSync.stop()
        }
        simStateMonitor.stop()
        hardwareGuardian.stop()
        signalingClient.stop()
        disconnectChecks.removeCallbacksAndMessages(null)
        audioEngine.onMediaFailure = null
        audioEngine.handsetOwner()?.let { id ->
            val ownership = BridgeInCallService.ownership(id)
            if (ownership.deferMute(dedicated)) {
                audioEngine.deferHandsetRelease(id)
                if (ownership.remote) BridgeInCallService.rejectOrHangup(id)
                else if (dedicated) BridgeInCallService.rejectRinging(id)
            }
        }
        try {
            rtcEngine.shutdown()
        } finally {
            val waiting = audioEngine.waitingForRemoval()
            if (waiting == null) audioEngine.shutdown()
            else {
                // disconnect() is asynchronous, even during an explicit service stop.
                drainingAudio = audioEngine
                checkRemovalLater(waiting)
            }
        }
        releaseCallWakeLock()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    // --- CallLifecycleObserver (from BridgeInCallService) ---

    override fun onInboundCallRinging(
        callId: String,
        subId: Int,
        slotIndex: Int,
        simLabel: String,
        callerNumber: String,
        callerName: String
    ) = signalingClient.dispatchCallEvent {
        if (!calls.isNew(callId) || !BridgeInCallService.isIncomingRinging(callId)) return@dispatchCallEvent
        signalingClient.ensureConnectedOrProbe()

        // Call-waiting isolation: never tear down an ongoing call's WebRTC/audio session for a 2nd incoming call!
        val currentBridged = activeBridgedCallId ?: audioEngine.waitingForRemoval()
        if (currentBridged != null && currentBridged != callId) {
            Log.w(TAG, "Auto-rejecting 2nd incoming call $callId ($callerNumber) while $currentBridged is active")
            calls.end(callId)
            if (BridgeInCallService.rejectOrHangup(callId)) displayGuard.waitingCallEnded(currentBridged)
            signalingClient.sendEnvelope("system.alert") {
                setSystemAlert(
                    SystemAlert.newBuilder()
                        .setAlertId(java.util.UUID.randomUUID().toString())
                        .setSeverity("info")
                        .setTitle("通话中第二路来电已自动拒接")
                        .setBody("[$simLabel] $callerNumber 在通话期间呼入，已自动拒接以保护当前通话不断线。")
                        .setTimestampMs(System.currentTimeMillis())
                        .build()
                )
            }
            return@dispatchCallEvent
        }

        if (!calls.begin(callId)) return@dispatchCallEvent
        displayGuard.begin(callId, outbound = false)
        acquireCallWakeLock()
        // Pre-establish muted WebRTC standby offer while handset stays ringing (not yet answered)
        val prepared = runCatching {
            rtcEngine.prepareMutedStandbyOffer(callId, quietSettings.enabled) { sdpOffer ->
                ringingOffer.submit(
                    CallInboundRinging.newBuilder()
                        .setCallId(callId)
                        .setSubId(subId)
                        .setSlotIndex(slotIndex)
                        .setSimLabel(simLabel)
                        .setCallerNumber(callerNumber)
                        .setCallerName(callerName)
                        .setSdpOffer(sdpOffer)
                        .build()
                )
            }
        }.onFailure { Log.e(TAG, "Could not prepare incoming bridge", it) }.getOrDefault(false)
        if (!prepared && BridgeInCallService.isCallAlive(callId)) {
            BridgeInCallService.rejectRinging(callId)
            failMedia(callId, "Unable to prepare incoming bridge")
        }
    }

    override fun onCallStateChanged(
        callId: String,
        telecomState: Int,
        subId: Int,
        slotIndex: Int,
        simLabel: String,
        remoteNumber: String
    ) = signalingClient.dispatchCallEvent {
        // An outgoing Call can arrive after cancellation. An incoming answer can
        // also reach ACTIVE after a hangup raced Telecom's asynchronous answer().
        if (calls.isEnded(callId) || audioEngine.waitingForRemoval() == callId) {
            if (BridgeInCallService.isRemotelyBridged(callId) && BridgeInCallService.isCallAlive(callId)) {
                BridgeInCallService.rejectOrHangup(callId)
            }
            return@dispatchCallEvent
        }
        if (!calls.owns(callId) || !BridgeInCallService.isCallAlive(callId)) return@dispatchCallEvent
        if (!BridgeInCallService.isRemotelyBridged(callId)) {
            // The user answered on the Android handset while our muted offer was
            // pending. Release only that offer and leave the cellular call alone.
            if (telecomState == Call.STATE_ACTIVE || telecomState == Call.STATE_HOLDING) {
                endBridge(callId)
                signalingClient.sendReliableControlEnvelope("call.hangup") {
                    setCallHangup(CallHangup.newBuilder().setCallId(callId)
                        .setReason(HangupReason.HANGUP_REASON_NORMAL_CLEARING)
                        .setDetail("Answered on Android handset").build())
                }
            }
            return@dispatchCallEvent
        }
        if ((telecomState == Call.STATE_CONNECTING || telecomState == Call.STATE_DIALING) &&
            !BridgeInCallService.isBridgedOutgoing(callId)) return@dispatchCallEvent

        val mapped = when (telecomState) {
            Call.STATE_AUDIO_PROCESSING, Call.STATE_SIMULATED_RINGING -> {
                // The network has answered but Telecom has not released audio
                // focus yet. Only a subsequent ACTIVE can start the bridge.
                advanceBackgroundAnswer(callId, BackgroundAnswer.Check.STATE_CHANGED)
                return@dispatchCallEvent
            }
            Call.STATE_CONNECTING -> {
                acquireCallWakeLock()
                promoteForegroundCallMode(inCall = true)
                audioEngine.notifyCallAlerting(false)
                rtcEngine.activateDigitalCallAudio(callConnected = false)
                CallState.CALL_STATE_DIALING
            }
            Call.STATE_DIALING -> {
                acquireCallWakeLock()
                promoteForegroundCallMode(inCall = true)
                audioEngine.notifyCallAlerting(true)
                rtcEngine.activateDigitalCallAudio(callConnected = false)
                CallState.CALL_STATE_ALERTING
            }
            Call.STATE_RINGING -> CallState.CALL_STATE_IOS_RINGING
            Call.STATE_ACTIVE -> {
                acquireCallWakeLock()
                promoteForegroundCallMode(inCall = true)
                val ready = runCatching {
                    audioEngine.notifyCallAlerting(false)
                    rtcEngine.activateDigitalCallAudio(callConnected = true)
                }.onFailure { Log.e(TAG, "Connected call audio initialization failed", it) }.getOrDefault(false)
                if (!BridgeInCallService.isCallAlive(callId)) return@dispatchCallEvent
                if (!ready) {
                    failMedia(callId, "Unable to start connected call audio")
                    return@dispatchCallEvent
                }
                CallState.CALL_STATE_ACTIVE
            }
            Call.STATE_HOLDING -> {
                rtcEngine.holdDigitalCallAudio()
                CallState.CALL_STATE_HOLDING
            }
            else -> return@dispatchCallEvent
        }

        signalingClient.sendReliableControlEnvelope("call.state_changed") {
            setCallStateChanged(
                CallStateChanged.newBuilder()
                    .setCallId(callId)
                    .setState(mapped)
                    .setSubId(subId)
                    .setSlotIndex(slotIndex)
                    .setSimLabel(simLabel)
                    .setRemoteNumber(remoteNumber)
                    .build()
            )
        }
    }

    override fun onDisconnecting(callId: String) {
        // A remote hangup may have no preceding iPhone command.
        displayGuard.prepare(callId, answer = false)
    }

    override fun onCallDisconnected(
        callId: String,
        disconnectCode: Int,
        reasonDetail: String,
        wasActive: Boolean
    ) {
        // Only onCallRemoved confirms a cellular disconnect. The iPhone may already
        // have ended our bridge, with its RTC teardown still blocking the FIFO.
        displayGuard.removed(callId) { activeBridgedCallId.let { it == null || it == callId } }
        signalingClient.dispatchCallEvent {
            audioEngine.telecomRemoved(callId)
            if (activeBridgedCallId == null && !BridgeInCallService.hasActiveCalls() &&
                !runCatching { getSystemService(TelecomManager::class.java).isInCall }.getOrDefault(true)) {
                audioEngine.recoverIdleMute()
            }
            // Remote cancellations have already ended the bridge. Never forget their IDs
            // when Telecom confirms removal, or a replayed dial could place a second call.
            if (!calls.owns(callId)) return@dispatchCallEvent
            endBridge(callId)

            val reason = when {
                !wasActive && (disconnectCode == DisconnectCause.MISSED || disconnectCode == DisconnectCause.REMOTE) ->
                    HangupReason.HANGUP_REASON_REMOTE_CANCEL
                disconnectCode == DisconnectCause.BUSY ->
                    HangupReason.HANGUP_REASON_USER_BUSY
                disconnectCode == DisconnectCause.ERROR ||
                    disconnectCode == DisconnectCause.RESTRICTED ||
                    disconnectCode == DisconnectCause.CONNECTION_MANAGER_NOT_SUPPORTED ->
                    HangupReason.HANGUP_REASON_NO_CARRIER
                disconnectCode == DisconnectCause.REMOTE ->
                    HangupReason.HANGUP_REASON_REMOTE_HANGUP
                else ->
                    HangupReason.HANGUP_REASON_NORMAL_CLEARING
            }

            signalingClient.sendReliableControlEnvelope("call.hangup") {
                setCallHangup(
                    CallHangup.newBuilder()
                        .setCallId(callId)
                        .setReason(reason)
                        .setDetail(reasonDetail)
                        .build()
                )
            }
        }
    }

    // --- Server Envelope Dispatcher ---

    private fun handleServerEnvelope(env: Envelope) {
        when {
            env.hasTurnCredentials() -> {
                rtcEngine.updateTurnCredentials(env.turnCredentials)
            }

            env.hasCallAnswer() -> calls.requestAnswer(
                id = env.callAnswer.callId,
                ringing = BridgeInCallService.Companion::isIncomingRinging,
                prepare = { callId ->
                    displayGuard.prepare(callId, answer = true)
                    promoteForegroundCallMode(inCall = true)
                    audioEngine.prepareIncomingAnswer(callId)
                },
                enqueue = signalingClient::dispatchCallEvent,
                recheck = audioEngine::recheckBeforeAnswer,
                submit = { id ->
                    synchronized(submissionLock) { !stopping && BridgeInCallService.answerCall(id) }.also { submitted ->
                        if (submitted) {
                            displayGuard.answered(id) { calls.owns(id) }
                            if (BridgeInCallService.hasBackgroundAnswer(id)) {
                                scheduleAnswerCheck(id, BackgroundAnswer.Check.PICKUP_CHECK, 1_200L)
                                scheduleAnswerCheck(id, BackgroundAnswer.Check.PICKUP_DEADLINE, 5_000L)
                            }
                        }
                    }
                },
                failed = { callId, detail ->
                    BridgeInCallService.rejectRinging(callId)
                    failMedia(callId, detail)
                }
            )

            env.hasCallReject() || env.hasCallHangup() -> {
                val callId = if (env.hasCallReject()) env.callReject.callId else env.callHangup.callId
                endBridge(callId, disconnect = true)
            }

            env.hasCallDial() -> {
                val dial = env.callDial
                if (!calls.isNew(dial.callId)) return
                // A new relay or a reconnect may have lost the previous call's state.
                // Never replace a live cellular call with another offer on this single-ADM gateway.
                val busy = activeBridgedCallId != null || audioEngine.waitingForRemoval() != null ||
                    BridgeInCallService.hasActiveCalls() ||
                    BridgeInCallService.hasPendingOutboundCall() ||
                    getSystemService(android.telecom.TelecomManager::class.java).isInCall
                if (busy || dial.sdpOffer.isBlank()) {
                    failDial(dial.callId,
                        if (busy) HangupReason.HANGUP_REASON_USER_BUSY else HangupReason.HANGUP_REASON_MEDIA_FAILURE,
                        if (busy) "Cellular call already active" else "Missing gateway media offer")
                    return
                }
                if (!calls.begin(dial.callId)) return
                displayGuard.begin(dial.callId, outbound = true)
                // Prepare both the modem and the separate Telecom tone route before placeCall.
                val prepared = runCatching {
                    acquireCallWakeLock()
                    promoteForegroundCallMode(inCall = true)
                    val ready = rtcEngine.acceptServerOffer(dial.callId, dial.sdpOffer, startMuted = false)
                    audioEngine.notifyCallAlerting(false)
                    val active = ready && audioEngine.prepareHandset(dial.callId) &&
                        rtcEngine.activateDigitalCallAudio(callConnected = false)
                    active && audioEngine.prepareOutgoingRingback()
                }.onFailure { Log.e(TAG, "Outbound media initialization failed", it) }.getOrDefault(false)
                if (!prepared) {
                    failDial(dial.callId, HangupReason.HANGUP_REASON_MEDIA_FAILURE, "Unable to start digital call audio")
                    return
                }
                // HAL setup can block. Drain cancellations already waiting on this same
                // FIFO before committing the outgoing call to Telecom.
                signalingClient.dispatchCallEvent {
                    if (!calls.owns(dial.callId)) return@dispatchCallEvent
                    if (!audioEngine.recheckBeforeAnswer(dial.callId)) {
                        failMedia(dial.callId, "Unable to isolate handset before dialing")
                        return@dispatchCallEvent
                    }
                    val placed = runCatching {
                        synchronized(submissionLock) {
                            !stopping && telecomController.placeOutgoingCall(
                                dial.calleeNumber, subId = dial.subId, bridgeCallId = dial.callId
                            )
                        }
                    }.getOrDefault(false)
                    if (!placed) failDial(dial.callId, HangupReason.HANGUP_REASON_NO_CARRIER, "TelecomManager.placeCall failed")
                }
            }

            env.hasCallDtmf() -> {
                val dtmf = env.callDtmf
                if (!calls.owns(dtmf.callId)) return
                val ch = dtmf.digit.singleOrNull() ?: return
                val dur = if (dtmf.durationMs > 0) dtmf.durationMs.toLong() else 160L
                BridgeInCallService.playDtmf(dtmf.callId, ch, dur)
            }

            env.hasCallHold() -> {
                val hold = env.callHold
                if (calls.owns(hold.callId)) BridgeInCallService.setCallHold(hold.callId, hold.onHold)
            }

            env.hasRtcSdp() -> {
                val sdp = env.rtcSdp
                if (sdp.callId != activeBridgedCallId) return
                when (sdp.sdpType) {
                    SdpType.SDP_TYPE_OFFER -> rtcEngine.acceptServerOffer(sdp.callId, sdp.sdp, startMuted = false)
                    SdpType.SDP_TYPE_ANSWER -> rtcEngine.acceptServerAnswer(sdp.callId, sdp.sdp)
                    else -> Unit
                }
            }

            env.hasRtcIce() -> {
                if (calls.acceptsIce(env.rtcIce.callId)) rtcEngine.addRemoteIceCandidate(env.rtcIce)
            }

            env.hasSmsOutbound() -> {
                smsSender.sendSms(env.smsOutbound)
            }

            env.hasDeviceCommand() -> {
                executeRemoteDeviceCommand(env.deviceCommand)
            }

            env.hasCallShieldPolicy() -> {
                CallShieldEngine.saveRemotePolicy(
                    applicationContext,
                    env.callShieldPolicy,
                    syncToOem = true,
                    fromRemoteServer = true,
                    onBeforeOemWrite = {
                        if (::oemHarassmentSync.isInitialized) {
                            oemHarassmentSync.suppressSelfEcho(1_500L)
                        }
                    }
                )
            }

            env.hasShieldLookupResponse() -> {
                val resp = env.shieldLookupResponse
                pendingCloudLookups.remove(resp.requestId)?.complete(resp)
            }
        }
    }

    fun pushLocalShieldPolicyUpdate(policy: CallShieldPolicy) {
        if (::oemHarassmentSync.isInitialized) {
            oemHarassmentSync.suppressSelfEcho(2_500L)
        }
        if (::signalingClient.isInitialized) {
            signalingClient.sendReliableControlEnvelope("shield.policy_update") {
                setCallShieldPolicy(policy)
            }
        }
    }

    private fun executeRemoteDeviceCommand(cmd: DeviceCommand) {
        val resultBuilder = DeviceCommandResult.newBuilder()
            .setCommandId(cmd.commandId)
            .setCommandType(cmd.commandType)

        when (cmd.commandType) {
            DeviceCommandType.DEVICE_COMMAND_TYPE_TOGGLE_AIRPLANE_RECOVER -> {
                if (activeBridgedCallId != null || BridgeInCallService.hasActiveCalls()) {
                    resultBuilder.setSuccess(false)
                        .setMessage("当前正在通话中，已拒绝飞行模式切换以防断线")
                } else {
                    val ok = hardwareGuardian.executeBasebandAirplaneCycle("iOS 远程手动重驻网")
                    resultBuilder.setSuccess(ok)
                        .setMessage(if (ok) "已完成飞行模式基带重启与重驻网" else "Root 飞行模式指令执行失败")
                }
            }

            DeviceCommandType.DEVICE_COMMAND_TYPE_SET_CHARGE_LIMIT -> {
                val battery = hardwareGuardian.setChargeLimitEnabled(cmd.boolArg)
                resultBuilder.setSuccess(true)
                    .setMessage("电池限充策略已设为: ${if (cmd.boolArg) "开启 (45%-55%)" else "关闭"}")
                    .putMetrics("battery_percent", battery.levelPercent.toString())
                    .putMetrics("temp_c", "%.1f".format(battery.temperatureC))
            }

            DeviceCommandType.DEVICE_COMMAND_TYPE_RUN_AUDIO_LOOPBACK_TEST -> {
                val metrics = LinkedHashMap<String, String>()
                metrics.putAll(audioEngine.runDiagnosticSelfTest())
                metrics.putAll(rtcEngine.runWebRtcSelfTest())
                val allOk = metrics["webrtc_native_loaded"] != "false" &&
                    metrics["webrtc_adm_jni_hooked"] != "false" &&
                    metrics["call_redirect_api_ready"] != "false"
                resultBuilder.setSuccess(allOk)
                    .setMessage(
                        if (allOk) "数字通话音频与 WebRTC 引擎诊断通过 (${DeviceProfile.displayModelLabel()})"
                        else "音频或 WebRTC 引擎自检发现异常 (${DeviceProfile.displayModelLabel()})"
                    )
                    .putAllMetrics(metrics)
            }

            DeviceCommandType.DEVICE_COMMAND_TYPE_SWITCH_AUDIO_STRATEGY -> {
                val strat = cmd.strArg.ifBlank { GatewayConfig.STRATEGY_AUTO }
                config.preferredAudioStrategy = strat
                simStateMonitor.emitCurrentSnapshot()
                resultBuilder.setSuccess(true)
                    .setMessage("音频策略已切换为 $strat")
            }

            DeviceCommandType.DEVICE_COMMAND_TYPE_FORCE_SYNC_STATUS -> {
                simStateMonitor.emitCurrentSnapshot()
                resultBuilder.setSuccess(true).setMessage("状态已实时同步")
            }

            else -> {
                resultBuilder.setSuccess(false).setMessage("未知指令")
            }
        }

        signalingClient.sendReliableControlEnvelope("device.command_result") {
            setDeviceCommandResult(resultBuilder.build())
        }
    }

    // --- Helpers ---

    fun getAudioEngine(): AdaptiveCallAudioEngine = audioEngine
    internal fun checkDisplayAccess() = displayGuard.checkAccess()
    internal fun displayAccessReady(): Boolean? = displayGuard.accessReady
    fun getTelecomController(): DualSimTelecomController = telecomController
    fun isSignalingOnline(): Boolean = ::signalingClient.isInitialized && signalingClient.isConnected
    fun getSignalingRttMs(): Long? = if (::signalingClient.isInitialized) signalingClient.currentRttMs else null
    fun getActiveRelayNodeSummary(): String =
        if (::signalingClient.isInitialized) signalingClient.activeNodeSummary else ""

    private fun scheduleAnswerCheck(id: String, check: BackgroundAnswer.Check, delayMs: Long) {
        disconnectChecks.postDelayed({
            signalingClient.dispatchCallEvent { advanceBackgroundAnswer(id, check) }
        }, delayMs)
    }

    private fun advanceBackgroundAnswer(id: String, check: BackgroundAnswer.Check) {
        if (!calls.owns(id) || audioEngine.waitingForRemoval() == id) return
        val ok = synchronized(submissionLock) {
            if (stopping) return
            BridgeInCallService.advanceBackgroundAnswer(id, check, { audioEngine.recheckBeforeAnswer(id) }) {
                scheduleAnswerCheck(id, BackgroundAnswer.Check.EXIT_CHECK, 800L)
                scheduleAnswerCheck(id, BackgroundAnswer.Check.EXIT_DEADLINE, 3_000L)
            }
        }
        if (!ok) failMedia(id, "Gateway background answer did not complete ($check)")
    }

    private fun endBridge(callId: String, disconnect: Boolean = false) {
        if (!calls.end(callId)) return
        ringingOffer.clear(callId)
        val keepMuted = BridgeInCallService.ownership(callId).deferMute(quietSettings.enabled)
        if (keepMuted && audioEngine.deferHandsetRelease(callId)) {
            checkRemovalLater(callId)
        }
        // Keep a placed but unmatched request until onCallAdded or TTL. No handset
        // call can be selected merely because its ID was supplied by the peer.
        if (disconnect && BridgeInCallService.isCallAlive(callId)) {
            displayGuard.prepare(callId, answer = false)
            BridgeInCallService.rejectOrHangup(callId)
        }
        runCatching { rtcEngine.closeActiveSession() }.onFailure {
            Log.e(TAG, "Media teardown failed", it)
            if (!audioEngine.isPhase0ProbeRunning) audioEngine.stopCallBridge()
        }
        promoteForegroundCallMode(inCall = false)
        releaseCallWakeLock()
    }

    // Normally onCallRemoved wins. Handle lost callbacks and unmatched dial requests
    // without releasing a new call's mute or relying on a fixed hangup delay.
    private fun checkRemovalLater(callId: String) {
        disconnectChecks.postDelayed({
            val detached = drainingAudio === audioEngine
            if (!detached && instance !== this) return@postDelayed
            if (audioEngine.waitingForRemoval() != callId) return@postDelayed
            // Inspect and retire on main, serialized with Telecom add/remove.
            // After stop there is no observer to cancel a late outgoing call.
            if (BridgeInCallService.isRemotelyBridged(callId) &&
                BridgeInCallService.isCallAlive(callId)) BridgeInCallService.rejectOrHangup(callId)
            val inCall = runCatching { getSystemService(TelecomManager::class.java).isInCall }.getOrNull()
            if (!BridgeInCallService.retireIfIdle(callId, inCall)) {
                checkRemovalLater(callId)
            } else if (detached) {
                drainingAudio = null
                audioEngine.shutdown()
            } else {
                signalingClient.dispatchCallEvent { audioEngine.telecomRemoved(callId) }
            }
        }, 1_000L)
    }

    private fun failMedia(callId: String, detail: String) {
        if (!calls.owns(callId)) return
        Log.e(TAG, detail)
        endBridge(callId, disconnect = BridgeInCallService.isRemotelyBridged(callId))
        signalingClient.sendReliableControlEnvelope("call.hangup") {
            setCallHangup(CallHangup.newBuilder().setCallId(callId)
                .setReason(HangupReason.HANGUP_REASON_MEDIA_FAILURE).setDetail(detail).build())
        }
    }

    private fun failDial(callId: String, reason: HangupReason, detail: String) {
        endBridge(callId)
        signalingClient.sendReliableControlEnvelope("call.hangup") {
            setCallHangup(CallHangup.newBuilder().setCallId(callId).setReason(reason).setDetail(detail).build())
        }
    }

    private fun acquireCallWakeLock() {
        if (callWakeLock?.isHeld == true) return
        val pm = getSystemService(PowerManager::class.java)
        callWakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "CellBridge:ActiveCallWakeLock").apply {
            acquire(60 * 60 * 1000L) // Max 1 hour safety cap
        }
    }

    private fun releaseCallWakeLock() {
        runCatching {
            if (callWakeLock?.isHeld == true) {
                callWakeLock?.release()
            }
        }
        callWakeLock = null
    }

    private fun startPersistentNotification() {
        val nm = getSystemService(NotificationManager::class.java)
        val channel = NotificationChannel(
            CHANNEL_ID,
            "AirCall Persistent Gateway",
            NotificationManager.IMPORTANCE_LOW
        ).apply {
            description = "Keeps Dual-SIM WebRTC & SMS Relay active"
            setShowBadge(false)
            enableVibration(false)
            enableLights(false)
            setSound(null, null)
        }
        nm.createNotificationChannel(channel)
        // The initial foreground promotion is mandatory. Only subsequent transitions are best effort.
        promoteForegroundCallMode(inCall = false).getOrThrow()
    }

    private fun promoteForegroundCallMode(inCall: Boolean): Result<Unit> {
        // API 33 uses the same manifest types for the entire service lifetime.
        val typed = Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE
        return notificationState.promote(inCall && typed) { callMode, text ->
            val notification = buildNotification(text)
            if (!typed) {
                startForeground(NOTIFICATION_ID, notification)
                return@promote
            }
            var types = ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE
            if (callMode) {
                types = types or ServiceInfo.FOREGROUND_SERVICE_TYPE_PHONE_CALL or
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
            }
            startForeground(NOTIFICATION_ID, notification, types)
        }.onFailure {
            Log.w(TAG, "Foreground type update failed (inCall=$inCall)", it)
        }
    }

    private fun updateNotificationStatus(statusText: String) {
        notificationState.update(statusText) {
            getSystemService(NotificationManager::class.java).notify(NOTIFICATION_ID, buildNotification(it))
        }.onFailure { Log.w(TAG, "Foreground notification update failed", it) }
    }

    private fun resetIdleAudioStateIfNoActiveCall() {
        if (audioEngine.waitingForRemoval() != null || BridgeInCallService.hasActiveCalls()) return
        runCatching {
            if (getSystemService(TelecomManager::class.java).isInCall) return
            val am = getSystemService(AudioManager::class.java)
            if (am.mode != AudioManager.MODE_NORMAL) am.mode = AudioManager.MODE_NORMAL
            audioEngine.recoverIdleMute()
        }
    }

    private fun buildNotification(statusText: String): Notification {
        val dedicated = quietSettings.enabled
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setLocalOnly(dedicated)
            .setVisibility(if (dedicated) NotificationCompat.VISIBILITY_SECRET else NotificationCompat.VISIBILITY_PRIVATE)
            .setContentTitle("AirCall (${DeviceProfile.displayModelLabel()})")
            .setContentText(statusText)
            .setSmallIcon(R.drawable.ic_stat_cellbridge)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setShowWhen(false)
            .build()
    }

    companion object {
        private const val TAG = "BridgeFgService"
        private const val CHANNEL_ID = "cellbridge_gateway_daemon"
        private const val NOTIFICATION_ID = 10011
        const val ACTION_RELOAD_CONFIG = "com.cellbridge.agent.ACTION_RELOAD_CONFIG"

        @Volatile
        var instance: BridgeForegroundService? = null
            private set

        // Main thread only. A fast service restart takes over the existing mute
        // guard so that an old cleanup cannot unmute a new call.
        private var drainingAudio: AdaptiveCallAudioEngine? = null

        private val pendingCloudLookups = ConcurrentHashMap<String, CompletableFuture<ShieldLookupResponse>>()

        fun canPerformCloudLookup(): Boolean {
            val svc = instance ?: return false
            return svc::signalingClient.isInitialized && svc.signalingClient.isConnected
        }

        fun queryCloudSpamLookup(
            callerNumber: String,
            slotIndex: Int,
            subId: Int,
            timeoutMs: Long = 240L
        ): ShieldDecision? {
            val svc = instance ?: return null
            if (!svc::signalingClient.isInitialized || !svc.signalingClient.isConnected) return null

            val reqId = UUID.randomUUID().toString()
            val future = CompletableFuture<ShieldLookupResponse>()
            pendingCloudLookups[reqId] = future
            try {
                val sent = svc.signalingClient.sendEnvelope("shield.lookup_req") {
                    setShieldLookupRequest(
                        ShieldLookupRequest.newBuilder()
                            .setRequestId(reqId)
                            .setCallerNumber(callerNumber)
                            .setSlotIndex(slotIndex)
                            .setSubId(subId)
                            .build()
                    )
                }
                if (!sent) return null
                val resp = future.get(timeoutMs, TimeUnit.MILLISECONDS)
                return if (resp.blocked) {
                    ShieldDecision(
                        blocked = true,
                        rule = resp.rule.ifBlank { "CLOUD_INTEL_FEDERATED" },
                        detail = resp.detail.ifBlank { "自建云端骚扰情报库自动拦截" }
                    )
                } else {
                    ShieldDecision(blocked = false)
                }
            } catch (_: Throwable) {
                return null
            } finally {
                pendingCloudLookups.remove(reqId)
            }
        }

        fun reportFederatedOemSpamEntries(entries: List<ShieldIntelEntry>) {
            if (entries.isEmpty()) return
            val svc = instance ?: return
            if (!svc::signalingClient.isInitialized || !svc.signalingClient.isConnected) return
            svc.signalingClient.sendReliableControlEnvelope("shield.intel_report") {
                setShieldIntelReport(
                    ShieldIntelReport.newBuilder()
                        .addAllEntries(entries)
                        .build()
                )
            }
        }

        fun ensureRunning(context: Context, reloadConfig: Boolean = false) {
            val intent = Intent(context, BridgeForegroundService::class.java).apply {
                if (reloadConfig) action = ACTION_RELOAD_CONFIG
            }
            runCatching {
                context.startForegroundService(intent)
            }.onFailure { err ->
                Log.w(TAG, "startForegroundService deferred (reload=$reloadConfig): ${err.message}")
            }
        }
    }
}
