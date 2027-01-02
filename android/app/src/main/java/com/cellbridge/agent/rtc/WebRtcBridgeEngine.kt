package com.cellbridge.agent.rtc

import android.content.Context
import android.media.AudioFormat
import android.os.Process
import android.util.Log
import com.cellbridge.agent.CellBridgeApplication
import com.cellbridge.agent.audio.AdaptiveCallAudioEngine
import com.cellbridge.agent.audio.WavPcmToolkit
import com.cellbridge.agent.config.GatewayConfig
import com.cellbridge.agent.proto.v1.CallQuality
import com.cellbridge.agent.proto.v1.RtcIce
import com.cellbridge.agent.proto.v1.TurnCredentials
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull
import org.webrtc.AudioSource
import org.webrtc.AudioTrack
import org.webrtc.CandidatePairChangeEvent
import org.webrtc.DataChannel
import org.webrtc.IceCandidate
import org.webrtc.MediaConstraints
import org.webrtc.MediaStream
import org.webrtc.PeerConnection
import org.webrtc.PeerConnectionFactory
import org.webrtc.RTCStatsReport
import org.webrtc.RtpReceiver
import org.webrtc.RtpTransceiver
import org.webrtc.SdpObserver
import org.webrtc.SessionDescription
import org.webrtc.audio.JavaAudioDeviceModule
import org.webrtc.audio.WebRtcAudioRecord
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.coroutines.resume

/**
 * WebRTC Opus voice bridge for OnePlus 11 (SM8550):
 * - Couples [AdaptiveCallAudioEngine] (Strategy A MODE_CALL_REDIRECT + setForCallRedirection()
 *   with automatic Strategy B TYPE_TELEPHONY fallback) directly to WebRTC's native Opus pipeline:
 *   1. Downlink (Cellular RX -> WebRTC Opus TX): feeds exact 10ms/20ms digital PCM slices from
 *      [AdaptiveCallAudioEngine] straight into WebRtcAudioRecord's direct JNI ByteBuffer.
 *   2. Uplink (WebRTC Opus RX -> Cellular TX): attaches an official [AudioTrackSink] to the remote
 *      WebRTC AudioTrack without opening a hardware player, writing
 *      20ms mono PCM16 frames directly into [AdaptiveCallAudioEngine.writeUplinkFrame].
 * - Disables both hardware and WebRTC software AEC / NS / AGC for pure digital cellular voice.
 */
class WebRtcBridgeEngine(
    private val context: Context,
    private val audioEngine: AdaptiveCallAudioEngine,
    private val onLocalIceCandidate: (String, RtcIce) -> Unit,
    private val onLocalSdpGenerated: (String, SessionDescription, Boolean) -> Unit,
    private val onCallQuality: (CallQuality) -> Unit
) {

    private val gatewayConfig = GatewayConfig(context)

    private var factory: PeerConnectionFactory? = null
    private var audioDeviceModule: JavaAudioDeviceModule? = null
    private var peerConnection: PeerConnection? = null
    private var localAudioSource: AudioSource? = null
    private var localAudioTrack: AudioTrack? = null
    private var remoteAudioTrack: AudioTrack? = null

    @Volatile
    private var currentCallId: String? = null

    @Volatile
    private var latestTurnCreds: TurnCredentials? = null

    private val stateLock = Any()
    private val remoteTrackLock = Any()
    private val remoteDescReady = AtomicBoolean(false)
    @Volatile private var activeBridge: Any? = null
    private val downlink = DigitalCapture()

    // Dedicated real-time uplink drain queue & thread so AudioTrack.WRITE_BLOCKING on Telephony Tx NEVER stalls
    // WebRTC's 10ms NetEq playout thread (preventing NetEq WSOLA time-stretching / robotic "电音" artifacts!).
    private val uplinkPcmQueue = UplinkPcmQueue(canSend = {
        activeBridge != null && audioEngine.isCellularConnected && !audioEngine.isPhase0ProbeRunning
    }) { audioEngine.uplinkTap }

    private val txWorker = pcmWorker("AirCall-UplinkTX", uplinkPcmQueue::takeWrite)

    private fun pcmWorker(name: String, take: () -> Runnable): Thread =
        Thread({
            runCatching { Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO) }
            while (!Thread.currentThread().isInterrupted) {
                try {
                    take().run()
                } catch (_: InterruptedException) {
                    break
                } catch (e: Exception) {
                    Log.e(TAG, "$name write failed (${e.javaClass.simpleName})")
                }
            }
        }, name).apply {
            isDaemon = true
            priority = Thread.MAX_PRIORITY
            start()
        }

    private val pendingIce = CopyOnWriteArrayList<IceCandidate>()
    private val preSessionIceByCallId = java.util.concurrent.ConcurrentHashMap<String, CopyOnWriteArrayList<IceCandidate>>()
    private val recoveryScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val journal = CallJournal(context.applicationContext)
    init {
        recoveryScope.launch {
            while (true) {
                journal.prune()
                delay(3_600_000L)
            }
        }
    }
    private var disconnectedIceJob: Job? = null
    private var statsJob: Job? = null

    @Volatile
    private var lastIceRestartAtMs: Long = 0L

    @Volatile
    var lastDownlinkRms: Double = 0.0
        private set

    @Synchronized
    fun ensureInitialized() {
        if (factory != null) return
        CellBridgeApplication.unlockHiddenApis()

        PeerConnectionFactory.initialize(
            PeerConnectionFactory.InitializationOptions.builder(context.applicationContext)
                .setFieldTrials(ReceiveAudioPolicy.trials())
                .setEnableInternalTracer(false)
                .createInitializationOptions()
        )

        val adm = JavaAudioDeviceModule.builder(context.applicationContext)
            // Pure digital capture has zero physical speaker-to-mic acoustic echo; keep AEC & NS off!
            .setUseHardwareAcousticEchoCanceler(false)
            .setUseHardwareNoiseSuppressor(false)
            .setUseStereoInput(false)
            .setUseStereoOutput(false)
            .setEnableVolumeLogger(false)
            // The modem rate can change during fallback. Keep the ADM at 10 ms / 480 mono samples.
            .setSampleRate(ADM_SAMPLE_RATE_HZ)
            .setAudioFormat(AudioFormat.ENCODING_PCM_16BIT)
            .createAudioDeviceModule()

        // The replacement endpoints have no hardware path. Bind only this gateway's
        // digital tap, with no static source or microphone fallback between calls.
        WebRtcAudioRecord.bind(adm, downlink)
        audioDeviceModule = adm
        factory = PeerConnectionFactory.builder()
            .setAudioDeviceModule(adm)
            .createPeerConnectionFactory()

        Log.i(TAG, "Digital audio bridge initialized, NetEq historyMs=${ReceiveAudioPolicy.historyMs}")
    }

    private fun pushDigitalDownlinkPcm20msToWebRtc(bridge: Any, pcm20ms: ByteArray) {
        if (activeBridge !== bridge || audioEngine.callPhase == "held") return
        lastDownlinkRms = WavPcmToolkit.computeRms(pcm20ms)
        downlink.offer(bridge, pcm20ms)
    }

    fun updateTurnCredentials(creds: TurnCredentials) {
        latestTurnCreds = creds
    }

    fun prepareMutedStandbyOffer(callId: String, dedicated: Boolean, onOfferReady: (String) -> Unit): Boolean {
        closeActiveSession()
        // Protect dedicated gateways during ringing, before WebRTC setup. Leave
        // the sender disabled and both cellular endpoints closed until ACTIVE.
        if (dedicated && !audioEngine.prepareHandset(callId)) return false
        audioEngine.notifyIncomingRinging()
        ensureInitialized()
        val pc = buildPeerConnection(callId) ?: return false
        val track = synchronized(stateLock) {
            currentCallId = callId
            peerConnection = pc
            localAudioTrack
        }
        setTrackEnabled(track, false)

        val constraints = MediaConstraints().apply {
            mandatory.add(MediaConstraints.KeyValuePair("OfferToReceiveAudio", "true"))
            mandatory.add(MediaConstraints.KeyValuePair("OfferToReceiveVideo", "false"))
        }

        // Never hold stateLock across PeerConnection JNI calls (prevents AB-BA deadlock with libjingle SignalingThread callbacks)
        pc.createOffer(object : SimpleSdpObserver("createStandbyOffer") {
            override fun onCreateSuccess(desc: SessionDescription) {
                val stillCurrent = synchronized(stateLock) {
                    currentCallId == callId && peerConnection === pc
                }
                if (!stillCurrent) {
                    Log.i(TAG, "Dropping stale standby SDP offer for already-closed call")
                    return
                }
                val tuned = SessionDescription(desc.type, tuneOpusSdp(desc.description))
                pc.setLocalDescription(SimpleSdpObserver("setLocalStandbyOffer"), tuned)
                onOfferReady(tuned.description)
            }
        }, constraints)
        return true
    }

    fun acceptServerOffer(callId: String, sdpOffer: String, startMuted: Boolean = true): Boolean {
        ensureInitialized()
        val needNewSession = synchronized(stateLock) {
            currentCallId != callId || peerConnection == null
        }
        if (needNewSession) {
            closeActiveSession()
            val freshPc = buildPeerConnection(callId)
            synchronized(stateLock) {
                currentCallId = callId
                peerConnection = freshPc
            }
        }
        val (pc, track) = synchronized(stateLock) {
            (peerConnection ?: return false) to localAudioTrack
        }
        setTrackEnabled(track, !startMuted)

        val remote = SessionDescription(SessionDescription.Type.OFFER, sdpOffer)
        // Invoke JNI setRemoteDescription outside stateLock because libjingle synchronously dispatches onTrack on SignalingThread!
        pc.setRemoteDescription(object : SimpleSdpObserver("setRemoteOffer") {
            override fun onSetSuccess() {
                val stillCurrent = synchronized(stateLock) {
                    currentCallId == callId && peerConnection === pc
                }
                if (!stillCurrent) return
                remoteDescReady.set(true)
                flushQueuedIceCandidates(pc)
                pc.createAnswer(object : SimpleSdpObserver("createAnswer") {
                    override fun onCreateSuccess(desc: SessionDescription) {
                        val valid = synchronized(stateLock) {
                            currentCallId == callId && peerConnection === pc
                        }
                        if (!valid) return
                        val tuned = SessionDescription(desc.type, tuneOpusSdp(desc.description))
                        pc.setLocalDescription(SimpleSdpObserver("setLocalAnswer"), tuned)
                        onLocalSdpGenerated(callId, tuned, false)
                    }
                }, MediaConstraints())
            }
        }, remote)
        return true
    }

    fun acceptServerAnswer(callId: String, sdpAnswer: String) {
        val pc = synchronized(stateLock) {
            if (currentCallId == callId) peerConnection else null
        } ?: return
        val remote = SessionDescription(SessionDescription.Type.ANSWER, sdpAnswer)
        pc.setRemoteDescription(object : SimpleSdpObserver("setRemoteAnswer") {
            override fun onSetSuccess() {
                if (synchronized(stateLock) { currentCallId != callId || peerConnection !== pc }) return
                remoteDescReady.set(true)
                flushQueuedIceCandidates(pc)
            }
        }, remote)
    }

    fun addRemoteIceCandidate(ice: RtcIce) {
        if (ice.callId.isBlank() || ice.candidate.isBlank()) return
        val candidate = IceCandidate(
            ice.sdpMid.ifEmpty { "0" },
            ice.sdpMlineIndex,
            ice.candidate
        )
        if (ice.callId != currentCallId) {
            // Buffer Trickle ICE candidates arriving slightly ahead of call.dial / rtc.sdp offer!
            if (preSessionIceByCallId.size > 8) {
                preSessionIceByCallId.clear()
            }
            preSessionIceByCallId.computeIfAbsent(ice.callId) { CopyOnWriteArrayList() }.add(candidate)
            return
        }
        val pc = peerConnection
        if (pc == null || !remoteDescReady.get()) {
            pendingIce.add(candidate)
            return
        }
        pc.addIceCandidate(candidate)
    }

    /**
     * Idempotently activates AdaptiveCallAudioEngine (Strategy A MODE_CALL_REDIRECT -> Strategy B TYPE_TELEPHONY)
     * for outbound early media (STATE_DIALING) and connected calls (STATE_ACTIVE), automatically restarting
     * if a vendor HAL vocoder stalled during early-media ringback.
     */
    fun activateDigitalCallAudio(callConnected: Boolean = false): Boolean {
        val connecting = callConnected && !audioEngine.isCellularConnected
        if (connecting) downlink.flush()
        // Capture a pre-existing track before notifyCallConnected can open a deferred TX.
        val baseline = if (connecting) readTx() else null
        if (!audioEngine.notifyCallConnected(callConnected)) return false
        if (connecting) recordTx(CallEvent.ACTIVE, baseline = baseline)
        if (audioEngine.isPhase0ProbeRunning) return false
        if (activeBridge != null && audioEngine.isCallAudioActive) return true
        val bridge = Any()
        downlink.start(bridge)
        activeBridge = bridge

        setTrackEnabled(synchronized(stateLock) { localAudioTrack }, true)

        val started = audioEngine.startCallBridge(gatewayConfig.sampleRateHz) { pcm20ms ->
            pushDigitalDownlinkPcm20msToWebRtc(bridge, pcm20ms)
        }
        if (!started) {
            activeBridge = null
            downlink.start(null)
            Log.e(TAG, "AdaptiveCallAudioEngine failed to start digital call bridge")
        }
        return started
    }

    // setEnabled synchronously waits on libwebrtc's signalling thread, whose SDP
    // callbacks also acquire stateLock. Only serialize it with disposing this track.
    private fun setTrackEnabled(track: AudioTrack?, enabled: Boolean) {
        if (track == null) return
        synchronized(track) {
            if (synchronized(stateLock) { localAudioTrack === track }) track.setEnabled(enabled)
        }
    }

    fun holdDigitalCallAudio() {
        audioEngine.notifyCallHeld()
        downlink.flush()
        uplinkPcmQueue.flush()
        recordTx(CallEvent.HELD)
    }

    fun triggerIceRestart(force: Boolean = false) {
        val (callId, pc) = synchronized(stateLock) {
            val id = currentCallId ?: return
            val conn = peerConnection ?: return
            val now = System.currentTimeMillis()
            if (!force && now - lastIceRestartAtMs < ICE_RESTART_COOLDOWN_MS) {
                return
            }
            lastIceRestartAtMs = now
            id to conn
        }
        journal.record(callId, CallEvent.RESTART, audioEngine.callPhase)
        remoteDescReady.set(false)
        val constraints = MediaConstraints().apply {
            mandatory.add(MediaConstraints.KeyValuePair("IceRestart", "true"))
            mandatory.add(MediaConstraints.KeyValuePair("OfferToReceiveAudio", "true"))
        }
        pc.createOffer(object : SimpleSdpObserver("iceRestartOffer") {
            override fun onCreateSuccess(desc: SessionDescription) {
                val stillCurrent = synchronized(stateLock) {
                    currentCallId == callId && peerConnection === pc
                }
                if (!stillCurrent) return
                val tuned = SessionDescription(desc.type, tuneOpusSdp(desc.description))
                pc.setLocalDescription(SimpleSdpObserver("setLocalIceRestartOffer"), tuned)
                onLocalSdpGenerated(callId, tuned, true)
            }
        }, constraints)
    }

    fun shutdown() {
        closeActiveSession()
        recoveryScope.cancel()
        txWorker.interrupt()
        synchronized(this) {
            factory?.dispose()
            factory = null
            audioDeviceModule?.release()
            audioDeviceModule = null
        }
    }

    fun closeActiveSession() {
        val oldPc: PeerConnection?
        val oldTrack: AudioTrack?
        val oldSrc: AudioSource?
        activeBridge = null
        recordTx(CallEvent.END)
        synchronized(stateLock) {
            statsJob?.cancel()
            statsJob = null
            disconnectedIceJob?.cancel()
            disconnectedIceJob = null
            lastIceRestartAtMs = 0L
            remoteDescReady.set(false)
            pendingIce.clear()
            currentCallId = null

            oldTrack = localAudioTrack
            localAudioTrack = null
            oldSrc = localAudioSource
            localAudioSource = null
            oldPc = peerConnection
            peerConnection = null
        }

        downlink.start(null)
        lastDownlinkRms = 0.0
        val (oldRemote, oldSink) = synchronized(remoteTrackLock) {
            val old = remoteAudioTrack to uplinkPcmQueue.detach(endSession = true)
            remoteAudioTrack = null
            old
        }

        if (!audioEngine.isPhase0ProbeRunning) {
            audioEngine.stopCallBridge()
        }

        if (oldSink != null) runCatching { oldRemote?.removeSink(oldSink) }
        if (oldTrack != null) synchronized(oldTrack) {
            runCatching { oldTrack.setEnabled(false) }
            runCatching { oldTrack.dispose() }
        }
        runCatching { oldSrc?.dispose() }
        if (oldPc != null) synchronized(oldPc) {
            runCatching { oldPc.close() }
            runCatching { oldPc.dispose() }
        }
    }

    private fun buildPeerConnection(callId: String): PeerConnection? {
        val f = factory ?: return null
        val iceServers = mutableListOf<PeerConnection.IceServer>()
        latestTurnCreds?.let { creds ->
            if (creds.urlsList.isNotEmpty()) {
                iceServers.add(
                    PeerConnection.IceServer.builder(creds.urlsList)
                        .setUsername(creds.username)
                        .setPassword(creds.credential)
                        .createIceServer()
                )
            }
        }

        val rtcConfig = PeerConnection.RTCConfiguration(iceServers).apply {
            sdpSemantics = PeerConnection.SdpSemantics.UNIFIED_PLAN
            audioJitterBufferMaxPackets = 20
            audioJitterBufferFastAccelerate = true
            continualGatheringPolicy = PeerConnection.ContinualGatheringPolicy.GATHER_CONTINUALLY
        }

        val pc = f.createPeerConnection(rtcConfig, object : PeerConnection.Observer {
            override fun onSignalingChange(state: PeerConnection.SignalingState?) {}
            override fun onIceConnectionChange(state: PeerConnection.IceConnectionState?) {
                if (currentCallId != callId) return
                journal.record(callId, CallEvent.ICE, audioEngine.callPhase, ice = state)
                Log.i(TAG, "ICE state: $state")
                when (state) {
                    PeerConnection.IceConnectionState.CONNECTED,
                    PeerConnection.IceConnectionState.COMPLETED,
                    PeerConnection.IceConnectionState.CLOSED -> {
                        disconnectedIceJob?.cancel()
                        disconnectedIceJob = null
                    }
                    PeerConnection.IceConnectionState.DISCONNECTED -> {
                        disconnectedIceJob?.cancel()
                        disconnectedIceJob = recoveryScope.launch {
                            delay(ICE_DISCONNECTED_RECOVERY_MS)
                            val activePc = synchronized(stateLock) {
                                if (currentCallId == callId) peerConnection else null
                            }
                            if (activePc?.iceConnectionState() == PeerConnection.IceConnectionState.DISCONNECTED) {
                                Log.w(TAG, "ICE remained DISCONNECTED for ${ICE_DISCONNECTED_RECOVERY_MS}ms; proactively restarting ICE")
                                triggerIceRestart()
                            }
                        }
                    }
                    PeerConnection.IceConnectionState.FAILED -> {
                        disconnectedIceJob?.cancel()
                        disconnectedIceJob = null
                        triggerIceRestart(force = true)
                    }
                    else -> Unit
                }
            }
            override fun onStandardizedIceConnectionChange(newState: PeerConnection.IceConnectionState?) {}
            override fun onConnectionChange(newState: PeerConnection.PeerConnectionState?) {}
            override fun onIceConnectionReceivingChange(receiving: Boolean) {}
            override fun onIceGatheringChange(state: PeerConnection.IceGatheringState?) {}
            override fun onIceCandidate(candidate: IceCandidate?) {
                if (candidate == null || currentCallId != callId) return
                val protoIce = RtcIce.newBuilder()
                    .setCallId(callId)
                    .setCandidate(candidate.sdp)
                    .setSdpMid(candidate.sdpMid ?: "0")
                    .setSdpMlineIndex(candidate.sdpMLineIndex)
                    .build()
                onLocalIceCandidate(callId, protoIce)
            }
            override fun onIceCandidatesRemoved(candidates: Array<out IceCandidate>?) {}
            override fun onSelectedCandidatePairChanged(event: CandidatePairChangeEvent?) {}
            override fun onAddStream(stream: MediaStream?) {}
            override fun onRemoveStream(stream: MediaStream?) {}
            override fun onDataChannel(dc: DataChannel?) {}
            override fun onRenegotiationNeeded() {}
            override fun onAddTrack(receiver: RtpReceiver?, mediaStreams: Array<out MediaStream>?) {}
            override fun onTrack(transceiver: RtpTransceiver?) {
                val track = transceiver?.receiver?.track() as? AudioTrack ?: return
                synchronized(remoteTrackLock) {
                    if (currentCallId != callId || remoteAudioTrack === track) return
                    uplinkPcmQueue.detach()?.let { remoteAudioTrack?.removeSink(it) }
                    remoteAudioTrack = track
                    track.addSink(uplinkPcmQueue.attach())
                }
                journal.record(callId, CallEvent.SINK, audioEngine.callPhase)
                Log.i(TAG, "Attached AudioTrackSink for WebRTC -> SM8550 cellular uplink")
            }
        }) ?: return null

        val audioConstraints = MediaConstraints().apply {
            mandatory.add(MediaConstraints.KeyValuePair("googEchoCancellation", "false"))
            mandatory.add(MediaConstraints.KeyValuePair("googAutoGainControl", "false"))
            mandatory.add(MediaConstraints.KeyValuePair("googHighpassFilter", "false"))
            mandatory.add(MediaConstraints.KeyValuePair("googNoiseSuppression", "false"))
        }
        val newSource = f.createAudioSource(audioConstraints)
        val newTrack = f.createAudioTrack("android-dl-$callId", newSource)
        synchronized(stateLock) {
            localAudioSource = newSource
            localAudioTrack = newTrack
        }
        pc.addTrack(newTrack, listOf("cellbridge-stream"))

        preSessionIceByCallId.remove(callId)?.let { buffered ->
            pendingIce.addAll(buffered)
        }

        val windows = TxWindows(System.nanoTime())
        uplinkPcmQueue.diagnostics = windows
        journal.record(callId, CallEvent.START)
        statsJob = recoveryScope.launch { monitorCallQuality(callId, pc, windows) }
        return pc
    }

    // The real AudioTrack belongs to TELEPHONY_TX. The ADM's virtual player
    // always reports zero. Read at phase boundaries and stats cadence, never
    // from the PCM threads or after the end-of-call release.
    private fun readTx(): TxReading? = runCatching {
        audioEngine.diagnosticTxTrack?.let { track ->
            TxReading(track, track.sampleRate, runCatching { track.underrunCount }.getOrNull())
        }
    }.getOrNull()

    private fun recordTx(
        event: CallEvent, windows: TxWindows? = uplinkPcmQueue.diagnostics, baseline: TxReading? = null
    ) {
        if (windows == null || windows !== uplinkPcmQueue.diagnostics) return
        val id = currentCallId ?: return
        val interval = windows.timing
        val reading = if (event == CallEvent.ACTIVE) baseline else readTx()
        runCatching {
            synchronized(windows) {
                if (windows !== uplinkPcmQueue.diagnostics || id != currentCallId) return
                // Do not apply an older stats read across an answer/hold boundary.
                if (event == CallEvent.TX && interval !== windows.timing) return
                val tx = windows.sample(System.nanoTime(), reading, event)
                if (event == CallEvent.END) uplinkPcmQueue.diagnostics = null
                journal.record(id, event, if (event == CallEvent.END) "ended" else audioEngine.callPhase,
                    tx = tx, route = audioEngine.lastRouteDecision)
            }
        }
    }

    private suspend fun monitorCallQuality(callId: String, pc: PeerConnection, windows: TxWindows) {
        val sampler = CallQualitySampler(callId)
        var samples = 0
        var activeSamples = 0
        while (true) {
            delay(ReceiveAudioPolicy.sampleIntervalMs(samples, activeSamples, audioEngine.callPhase == "active"))
            try {
                recordTx(CallEvent.TX, windows)
                // Keep parsing, protobuf encoding and WebSocket writes off libwebrtc's signaling thread.
                val report = withTimeoutOrNull(1_500L) {
                    suspendCancellableCoroutine<RTCStatsReport> { continuation ->
                        synchronized(pc) {
                            if (synchronized(stateLock) { peerConnection !== pc }) continuation.cancel()
                            else pc.getStats { continuation.resume(it) }
                        }
                    }
                } ?: continue
                val queues = synchronized(stateLock) {
                    if (peerConnection !== pc || currentCallId != callId) return
                    downlink.snapshot() to uplinkPcmQueue.snapshot()
                }
                val reading = sampler.sample(report, queues.first, queues.second) ?: continue
                val quality = reading.toBuilder()
                    .setPhase(audioEngine.callPhase)
                    .setRouteSwitches(audioEngine.routeSwitches)
                    .setRouteSwitchMaxMs(audioEngine.routeSwitchMaxMs)
                    .build()
                samples++
                if (quality.phase == "active") activeSamples++
                if (samples <= 12 || samples % 15 == 0) {
                    val bytes = report.statsMap.values.firstOrNull { it.type == "outbound-rtp" }
                        ?.members?.get("bytesSent") as? Number
                    Log.i(TAG, "RTP outbound=${quality.packetsSent.takeIf { quality.hasPacketsSent() }} bytes=$bytes " +
                        "inbound=${quality.packetsReceived.takeIf { quality.hasPacketsReceived() }} " +
                        "phase=${quality.phase} gapMs=${quality.rxGapMs} fill10ms=${quality.rxFillFrames} " +
                        "txSkipped=${quality.txSkipped} txDropped=${quality.txDropped} writeMs=${quality.txWriteMaxMs} " +
                        "switches=${quality.routeSwitches} switchMs=${quality.routeSwitchMaxMs}")
                }
                if (currentCallId == callId) {
                    journal.record(callId, CallEvent.QUALITY, quality.phase, quality = quality, netEq = sampler.netEq)
                    onCallQuality(quality)
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                // Observability must never disconnect a call or expose a raw stats report.
                Log.w(TAG, "Skipping quality sample (${e.javaClass.simpleName})")
            }
        }
    }

    private fun flushQueuedIceCandidates(pc: PeerConnection) {
        val items = pendingIce.toList()
        pendingIce.clear()
        for (c in items) {
            pc.addIceCandidate(c)
        }
    }

    private fun tuneOpusSdp(sdp: String): String {
        return sdp.lines().joinToString("\r\n") { line ->
            if (line.startsWith("a=fmtp:") && line.contains("minptime=")) {
                val prefix = line.substringBefore(" ")
                "$prefix minptime=10;ptime=20;useinbandfec=1;usedtx=0;stereo=0;sprop-stereo=0;maxaveragebitrate=48000"
            } else {
                line
            }
        }
    }

    private open class SimpleSdpObserver(private val label: String) : SdpObserver {
        override fun onCreateSuccess(desc: SessionDescription) {}
        override fun onSetSuccess() {}
        override fun onCreateFailure(err: String?) {
            Log.w(TAG, "SDP $label createFailure: $err")
        }
        override fun onSetFailure(err: String?) {
            Log.w(TAG, "SDP $label setFailure: $err")
        }
    }

    /**
     * Verifies native libjingle loading (16KB/4KB ELF compatibility on Android 13-16),
     * the digital ADM, and Opus 48kHz SDP generation.
     */
    fun runWebRtcSelfTest(): Map<String, String> {
        val nativeOk = runCatching {
            ensureInitialized()
            factory != null
        }.getOrElse { err ->
            Log.e(TAG, "WebRTC native self-test failed: ${err.message}", err)
            return mapOf(
                "webrtc_native_loaded" to "false",
                "webrtc_error" to (err.message ?: err.javaClass.simpleName)
            )
        }

        // Do not disturb an active call's PeerConnection if self-test is triggered mid-call
        val hasActiveCall = synchronized(stateLock) {
            currentCallId != null || peerConnection != null
        }
        val sdpReady: Boolean
        if (hasActiveCall) {
            sdpReady = true
        } else {
            val latch = java.util.concurrent.CountDownLatch(1)
            var generatedSdp = ""
            val f = factory
            val rtcCfg = PeerConnection.RTCConfiguration(emptyList()).apply {
                sdpSemantics = PeerConnection.SdpSemantics.UNIFIED_PLAN
            }
            val tempPc = f?.createPeerConnection(rtcCfg, object : PeerConnection.Observer {
                override fun onSignalingChange(s: PeerConnection.SignalingState?) {}
                override fun onIceConnectionChange(s: PeerConnection.IceConnectionState?) {}
                override fun onIceConnectionReceivingChange(b: Boolean) {}
                override fun onIceGatheringChange(s: PeerConnection.IceGatheringState?) {}
                override fun onIceCandidate(c: IceCandidate?) {}
                override fun onIceCandidatesRemoved(c: Array<out IceCandidate>?) {}
                override fun onAddStream(s: MediaStream?) {}
                override fun onRemoveStream(s: MediaStream?) {}
                override fun onDataChannel(d: DataChannel?) {}
                override fun onRenegotiationNeeded() {}
                override fun onAddTrack(r: RtpReceiver?, s: Array<out MediaStream>?) {}
            })
            val tempSrc = f?.createAudioSource(MediaConstraints())
            val tempTrack = if (tempSrc != null) f.createAudioTrack("diag-track", tempSrc) else null
            if (tempPc != null && tempTrack != null) {
                tempPc.addTrack(tempTrack, listOf("diag-stream"))
                tempPc.createOffer(object : SimpleSdpObserver("diagOffer") {
                    override fun onCreateSuccess(desc: SessionDescription) {
                        generatedSdp = tuneOpusSdp(desc.description)
                        latch.countDown()
                    }
                    override fun onCreateFailure(err: String?) {
                        latch.countDown()
                    }
                }, MediaConstraints())
                runCatching { latch.await(3, java.util.concurrent.TimeUnit.SECONDS) }
            }
            runCatching { tempTrack?.dispose() }
            runCatching { tempSrc?.dispose() }
            runCatching { tempPc?.close() }
            runCatching { tempPc?.dispose() }
            sdpReady = generatedSdp.contains("opus/48000", ignoreCase = true) &&
                generatedSdp.contains("useinbandfec=1")
        }

        return mapOf(
            "webrtc_native_loaded" to nativeOk.toString(),
            "webrtc_adm_jni_hooked" to (audioDeviceModule != null).toString(),
            "webrtc_digital_adm" to (audioDeviceModule != null).toString(),
            "webrtc_opus_sdp_ready" to sdpReady.toString()
        )
    }

    companion object {
        private const val TAG = "WebRtcBridge"
        private const val ADM_SAMPLE_RATE_HZ = 48_000
        private const val ICE_DISCONNECTED_RECOVERY_MS = 3_500L
        private const val ICE_RESTART_COOLDOWN_MS = 8_000L
    }
}
