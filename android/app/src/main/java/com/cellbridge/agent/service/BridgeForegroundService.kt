package com.cellbridge.agent.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.os.IBinder
import android.os.PowerManager
import android.telecom.Call
import android.telecom.DisconnectCause
import android.util.Log
import com.cellbridge.agent.audio.AdaptiveCallAudioEngine
import com.cellbridge.agent.config.GatewayConfig
import com.cellbridge.agent.hardware.HardwareGuardian
import com.cellbridge.agent.hardware.SimStateMonitor
import com.cellbridge.agent.proto.v1.AudioEngineTelemetry
import com.cellbridge.agent.proto.v1.CallHangup
import com.cellbridge.agent.proto.v1.CallInboundRinging
import com.cellbridge.agent.proto.v1.CallState
import com.cellbridge.agent.proto.v1.CallStateChanged
import com.cellbridge.agent.proto.v1.DeviceCommand
import com.cellbridge.agent.proto.v1.DeviceCommandResult
import com.cellbridge.agent.proto.v1.DeviceCommandType
import com.cellbridge.agent.proto.v1.Envelope
import com.cellbridge.agent.proto.v1.HangupReason
import com.cellbridge.agent.proto.v1.RtcSdp
import com.cellbridge.agent.proto.v1.SdpType
import com.cellbridge.agent.rtc.WebRtcBridgeEngine
import com.cellbridge.agent.signaling.SignalingClient
import com.cellbridge.agent.sms.DualSimSmsSender
import com.cellbridge.agent.sms.SmsContentObserver
import com.cellbridge.agent.sms.SmsDeliveryCallbacks
import com.cellbridge.agent.sms.SmsIngestHub
import com.cellbridge.agent.telecom.BridgeInCallService
import com.cellbridge.agent.telecom.CallLifecycleObserver
import com.cellbridge.agent.telecom.DualSimTelecomController
import org.webrtc.SessionDescription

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
    private lateinit var smsSender: DualSimSmsSender
    private lateinit var hardwareGuardian: HardwareGuardian
    private lateinit var simStateMonitor: SimStateMonitor
    private lateinit var signalingClient: SignalingClient

    private var callWakeLock: PowerManager.WakeLock? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
        config = GatewayConfig(this)
        startPersistentNotification("Initializing PHB110 Gateway...")

        telecomController = DualSimTelecomController(this)
        audioEngine = AdaptiveCallAudioEngine(this)
        smsSender = DualSimSmsSender(this)
        smsObserver = SmsContentObserver(this)

        signalingClient = SignalingClient(
            context = this,
            onEnvelopeReceived = ::handleServerEnvelope,
            onConnectionChanged = { online ->
                updateNotificationStatus(if (online) "Connected to Relay Server" else "Reconnecting to Relay Server...")
                if (online && ::simStateMonitor.isInitialized) {
                    simStateMonitor.emitCurrentSnapshot()
                }
            }
        )

        rtcEngine = WebRtcBridgeEngine(
            context = this,
            audioEngine = audioEngine,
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
            }
        )

        simStateMonitor = SimStateMonitor(
            context = this,
            guardian = hardwareGuardian,
            audioTelemetryProvider = {
                AudioEngineTelemetry.newBuilder()
                    .setActiveStrategy(audioEngine.activeStrategyName)
                    .setSampleRateHz(config.sampleRateHz)
                    .setFrameMs(20)
                    .setAecDisabled(true)
                    .setCallAudioActive(audioEngine.isCallAudioActive)
                    .build()
            },
            onSyncReady = { sync ->
                signalingClient.sendEnvelope("sim.status_sync") { setSimStatusSync(sync) }
            }
        )

        BridgeInCallService.observer = this
        SmsIngestHub.listener = { inbound ->
            signalingClient.sendReliableInboundSms(inbound)
        }
        SmsDeliveryCallbacks.onResult = { result ->
            signalingClient.sendEnvelope("sms.send_result") { setSmsSendResult(result) }
        }

        smsObserver.register()
        hardwareGuardian.start()
        simStateMonitor.start()
        signalingClient.start()

        Log.i(TAG, "BridgeForegroundService fully started")
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_RELOAD_CONFIG && ::signalingClient.isInitialized) {
            signalingClient.reconnectWithLatestConfig()
        }
        return START_STICKY
    }

    override fun onDestroy() {
        if (instance === this) {
            instance = null
        }
        BridgeInCallService.observer = null
        SmsIngestHub.listener = null
        SmsDeliveryCallbacks.onResult = null

        smsObserver.unregister()
        simStateMonitor.stop()
        hardwareGuardian.stop()
        rtcEngine.closeActiveSession()
        audioEngine.stopCallBridge()
        signalingClient.stop()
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
    ) {
        acquireCallWakeLock()
        // Pre-establish muted WebRTC standby offer while handset stays ringing (not yet answered)
        rtcEngine.prepareMutedStandbyOffer(callId) { sdpOffer ->
            signalingClient.sendEnvelope("call.inbound_ringing") {
                setCallInboundRinging(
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
        }
    }

    override fun onCallStateChanged(
        callId: String,
        telecomState: Int,
        subId: Int,
        slotIndex: Int,
        simLabel: String,
        remoteNumber: String
    ) {
        val mapped = when (telecomState) {
            Call.STATE_DIALING -> {
                acquireCallWakeLock()
                rtcEngine.activateDigitalCallAudio()
                CallState.CALL_STATE_DIALING
            }
            Call.STATE_RINGING -> CallState.CALL_STATE_IOS_RINGING
            Call.STATE_ACTIVE -> {
                acquireCallWakeLock()
                rtcEngine.activateDigitalCallAudio()
                CallState.CALL_STATE_ACTIVE
            }
            Call.STATE_HOLDING -> CallState.CALL_STATE_HOLDING
            else -> return
        }

        signalingClient.sendEnvelope("call.state_changed") {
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

    override fun onCallDisconnected(
        callId: String,
        disconnectCode: Int,
        reasonDetail: String,
        wasActive: Boolean
    ) {
        rtcEngine.closeActiveSession()
        releaseCallWakeLock()

        val reason = when {
            !wasActive && (disconnectCode == DisconnectCause.MISSED || disconnectCode == DisconnectCause.REMOTE) ->
                HangupReason.HANGUP_REASON_REMOTE_CANCEL
            disconnectCode == DisconnectCause.BUSY ->
                HangupReason.HANGUP_REASON_USER_BUSY
            disconnectCode == DisconnectCause.REMOTE ->
                HangupReason.HANGUP_REASON_REMOTE_HANGUP
            else ->
                HangupReason.HANGUP_REASON_NORMAL_CLEARING
        }

        signalingClient.sendEnvelope("call.hangup") {
            setCallHangup(
                CallHangup.newBuilder()
                    .setCallId(callId)
                    .setReason(reason)
                    .setDetail(reasonDetail)
                    .build()
            )
        }
    }

    // --- Server Envelope Dispatcher ---

    private fun handleServerEnvelope(env: Envelope) {
        when {
            env.hasTurnCredentials() -> {
                rtcEngine.updateTurnCredentials(env.turnCredentials)
            }

            env.hasCallAnswer() -> {
                val callId = env.callAnswer.callId
                BridgeInCallService.answerCall(callId)
            }

            env.hasCallReject() -> {
                val callId = env.callReject.callId
                BridgeInCallService.rejectOrHangup(callId)
                rtcEngine.closeActiveSession()
            }

            env.hasCallDial() -> {
                val dial = env.callDial
                acquireCallWakeLock()
                BridgeInCallService.pendingOutboundCallId = dial.callId
                if (dial.sdpOffer.isNotEmpty()) {
                    rtcEngine.acceptServerOffer(dial.callId, dial.sdpOffer, startMuted = false)
                }
                val placed = telecomController.placeOutgoingCall(dial.calleeNumber, subId = dial.subId)
                if (!placed) {
                    BridgeInCallService.pendingOutboundCallId = null
                    rtcEngine.closeActiveSession()
                    signalingClient.sendEnvelope("call.hangup") {
                        setCallHangup(
                            CallHangup.newBuilder()
                                .setCallId(dial.callId)
                                .setReason(HangupReason.HANGUP_REASON_NO_CARRIER)
                                .setDetail("TelecomManager.placeCall failed")
                                .build()
                        )
                    }
                }
            }

            env.hasCallDtmf() -> {
                val dtmf = env.callDtmf
                val ch = dtmf.digit.firstOrNull() ?: return
                val dur = if (dtmf.durationMs > 0) dtmf.durationMs.toLong() else 160L
                BridgeInCallService.playDtmf(dtmf.callId, ch, dur)
            }

            env.hasCallHangup() -> {
                BridgeInCallService.rejectOrHangup(env.callHangup.callId)
                rtcEngine.closeActiveSession()
                releaseCallWakeLock()
            }

            env.hasRtcSdp() -> {
                val sdp = env.rtcSdp
                when (sdp.sdpType) {
                    SdpType.SDP_TYPE_OFFER -> rtcEngine.acceptServerOffer(sdp.callId, sdp.sdp, startMuted = false)
                    SdpType.SDP_TYPE_ANSWER -> rtcEngine.acceptServerAnswer(sdp.callId, sdp.sdp)
                    else -> Unit
                }
            }

            env.hasRtcIce() -> {
                rtcEngine.addRemoteIceCandidate(env.rtcIce)
            }

            env.hasSmsOutbound() -> {
                smsSender.sendSms(env.smsOutbound)
            }

            env.hasDeviceCommand() -> {
                executeRemoteDeviceCommand(env.deviceCommand)
            }
        }
    }

    private fun executeRemoteDeviceCommand(cmd: DeviceCommand) {
        val resultBuilder = DeviceCommandResult.newBuilder()
            .setCommandId(cmd.commandId)
            .setCommandType(cmd.commandType)

        when (cmd.commandType) {
            DeviceCommandType.DEVICE_COMMAND_TYPE_TOGGLE_AIRPLANE_RECOVER -> {
                val ok = hardwareGuardian.executeBasebandAirplaneCycle("iOS 远程手动重驻网")
                resultBuilder.setSuccess(ok)
                    .setMessage(if (ok) "已完成飞行模式基带重启与重驻网" else "Root 飞行模式指令执行失败")
            }

            DeviceCommandType.DEVICE_COMMAND_TYPE_SET_CHARGE_LIMIT -> {
                val battery = hardwareGuardian.setChargeLimitEnabled(cmd.boolArg)
                resultBuilder.setSuccess(true)
                    .setMessage("电池限充策略已设为: ${if (cmd.boolArg) "开启 (45%-55%)" else "关闭"}")
                    .putMetrics("battery_percent", battery.levelPercent.toString())
                    .putMetrics("temp_c", "%.1f".format(battery.temperatureC))
            }

            DeviceCommandType.DEVICE_COMMAND_TYPE_RUN_AUDIO_LOOPBACK_TEST -> {
                val metrics = audioEngine.runDiagnosticSelfTest()
                resultBuilder.setSuccess(true)
                    .setMessage("SM8550 音频诊断通过")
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

        signalingClient.sendEnvelope("device.command_result") {
            setDeviceCommandResult(resultBuilder.build())
        }
    }

    // --- Helpers ---

    fun getAudioEngine(): AdaptiveCallAudioEngine = audioEngine
    fun getTelecomController(): DualSimTelecomController = telecomController
    fun isSignalingOnline(): Boolean = ::signalingClient.isInitialized && signalingClient.isConnected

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

    private fun startPersistentNotification(statusText: String) {
        val nm = getSystemService(NotificationManager::class.java)
        val channel = NotificationChannel(
            CHANNEL_ID,
            "CellBridge Persistent Gateway",
            NotificationManager.IMPORTANCE_LOW
        ).apply {
            description = "Keeps OnePlus 11 Dual-SIM WebRTC & SMS Relay active"
            setShowBadge(false)
        }
        nm.createNotificationChannel(channel)
        startForeground(NOTIFICATION_ID, buildNotification(statusText))
    }

    private fun updateNotificationStatus(statusText: String) {
        val nm = getSystemService(NotificationManager::class.java)
        nm.notify(NOTIFICATION_ID, buildNotification(statusText))
    }

    private fun buildNotification(statusText: String): Notification {
        return Notification.Builder(this, CHANNEL_ID)
            .setContentTitle("CellBridge Gateway (PHB110)")
            .setContentText(statusText)
            .setSmallIcon(android.R.drawable.stat_sys_phone_call)
            .setOngoing(true)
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

        fun ensureRunning(context: Context, reloadConfig: Boolean = false) {
            val intent = Intent(context, BridgeForegroundService::class.java).apply {
                if (reloadConfig) action = ACTION_RELOAD_CONFIG
            }
            context.startForegroundService(intent)
        }
    }
}
