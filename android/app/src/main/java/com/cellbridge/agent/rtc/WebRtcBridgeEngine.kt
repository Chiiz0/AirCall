package com.cellbridge.agent.rtc

import android.content.Context
import android.media.MediaRecorder
import android.util.Log
import com.cellbridge.agent.CellBridgeApplication
import com.cellbridge.agent.audio.AdaptiveCallAudioEngine
import com.cellbridge.agent.audio.WavPcmToolkit
import com.cellbridge.agent.config.GatewayConfig
import com.cellbridge.agent.proto.v1.RtcIce
import com.cellbridge.agent.proto.v1.TurnCredentials
import org.webrtc.AudioSource
import org.webrtc.AudioTrack
import org.webrtc.AudioTrackSink
import org.webrtc.CandidatePairChangeEvent
import org.webrtc.DataChannel
import org.webrtc.IceCandidate
import org.webrtc.MediaConstraints
import org.webrtc.MediaStream
import org.webrtc.PeerConnection
import org.webrtc.PeerConnectionFactory
import org.webrtc.RtpReceiver
import org.webrtc.RtpTransceiver
import org.webrtc.SdpObserver
import org.webrtc.SessionDescription
import org.webrtc.audio.JavaAudioDeviceModule
import java.lang.reflect.Field
import java.lang.reflect.Method
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicBoolean

/**
 * WebRTC Opus voice bridge for OnePlus 11 (SM8550):
 * - Couples [AdaptiveCallAudioEngine] (Strategy A MODE_CALL_REDIRECT + setForCallRedirection()
 *   with automatic Strategy B TYPE_TELEPHONY fallback) directly to WebRTC's native Opus pipeline:
 *   1. Downlink (Cellular RX -> WebRTC Opus TX): feeds exact 10ms/20ms digital PCM slices from
 *      [AdaptiveCallAudioEngine] straight into WebRtcAudioRecord's direct JNI ByteBuffer.
 *   2. Uplink (WebRTC Opus RX -> Cellular TX): attaches an official [AudioTrackSink] to the remote
 *      WebRTC AudioTrack while muting JavaAudioDeviceModule's default speaker output, writing
 *      20ms mono PCM16 frames directly into [AdaptiveCallAudioEngine.writeUplinkFrame].
 * - Disables both hardware and WebRTC software AEC / NS / AGC for pure digital cellular voice.
 */
class WebRtcBridgeEngine(
    private val context: Context,
    private val audioEngine: AdaptiveCallAudioEngine,
    private val onLocalIceCandidate: (String, RtcIce) -> Unit,
    private val onLocalSdpGenerated: (String, SessionDescription, Boolean) -> Unit
) {

    private val gatewayConfig = GatewayConfig(context)

    private var factory: PeerConnectionFactory? = null
    private var audioDeviceModule: JavaAudioDeviceModule? = null
    private var peerConnection: PeerConnection? = null
    private var localAudioSource: AudioSource? = null
    private var localAudioTrack: AudioTrack? = null
    private var remoteAudioTrack: AudioTrack? = null

    // Cached JNI reflection handles on JavaAudioDeviceModule.audioInput (WebRtcAudioRecord)
    private var admAudioInputObj: Any? = null
    private var byteBufferField: Field? = null
    private var nativeAudioRecordField: Field? = null
    private var audioThreadField: Field? = null
    private var rawAudioRecordField: Field? = null
    private var nativeDataIsRecordedMethod: Method? = null

    @Volatile
    private var currentCallId: String? = null

    @Volatile
    private var latestTurnCreds: TurnCredentials? = null

    private val remoteDescReady = AtomicBoolean(false)
    private val digitalBridgeActive = AtomicBoolean(false)
    private val pendingIce = CopyOnWriteArrayList<IceCandidate>()

    @Volatile
    var lastDownlinkRms: Double = 0.0
        private set

    // Accumulates two 10ms decoded WebRTC PCM chunks into one exact 20ms frame for AdaptiveCallAudioEngine
    private val uplinkFrameAccumulator = object : AudioTrackSink {
        private var stagingBuffer = ByteArray(0)
        private var stagedBytes = 0

        @Synchronized
        override fun onData(
            audioData: ByteBuffer,
            bitsPerSample: Int,
            sampleRate: Int,
            numberOfChannels: Int,
            numberOfFrames: Int,
            absoluteCaptureTimestampMs: Long
        ) {
            if (!digitalBridgeActive.get() || bitsPerSample != 16 || numberOfFrames <= 0) return
            val target20msBytes = WavPcmToolkit.frameBytesForRate(sampleRate)
            if (stagingBuffer.size != target20msBytes) {
                stagingBuffer = ByteArray(target20msBytes)
                stagedBytes = 0
            }

            val monoBytes = if (numberOfChannels == 1) {
                val len = (numberOfFrames * 2).coerceAtMost(audioData.remaining())
                val out = ByteArray(len)
                val dup = audioData.slice()
                dup.get(out, 0, len)
                out
            } else {
                // Downmix interleaved stereo 16-bit PCM to mono 16-bit LE
                val dup = audioData.slice().order(ByteOrder.LITTLE_ENDIAN)
                val out = ByteBuffer.allocate(numberOfFrames * 2).order(ByteOrder.LITTLE_ENDIAN)
                for (i in 0 until numberOfFrames) {
                    if (dup.remaining() < numberOfChannels * 2) break
                    var sum = 0
                    for (ch in 0 until numberOfChannels) {
                        sum += dup.short.toInt()
                    }
                    out.putShort((sum / numberOfChannels).toShort())
                }
                out.array()
            }

            var srcOffset = 0
            while (srcOffset < monoBytes.size) {
                val space = stagingBuffer.size - stagedBytes
                val toCopy = minOf(space, monoBytes.size - srcOffset)
                System.arraycopy(monoBytes, srcOffset, stagingBuffer, stagedBytes, toCopy)
                stagedBytes += toCopy
                srcOffset += toCopy

                if (stagedBytes == stagingBuffer.size) {
                    audioEngine.writeUplinkFrame(stagingBuffer.copyOf())
                    stagedBytes = 0
                }
            }
        }
    }

    @Synchronized
    fun ensureInitialized() {
        if (factory != null) return
        CellBridgeApplication.unlockHiddenApis()

        PeerConnectionFactory.initialize(
            PeerConnectionFactory.InitializationOptions.builder(context.applicationContext)
                .setEnableInternalTracer(false)
                .createInitializationOptions()
        )

        val adm = JavaAudioDeviceModule.builder(context.applicationContext)
            // Pure digital capture has zero physical speaker-to-mic acoustic echo; keep AEC & NS off!
            .setUseHardwareAcousticEchoCanceler(false)
            .setUseHardwareNoiseSuppressor(false)
            .setUseStereoInput(false)
            .setUseStereoOutput(false)
            .setSampleRate(gatewayConfig.sampleRateHz)
            // Use standard MIC only for WebRTC's initial buffer setup; physical MIC is stopped as soon
            // as AdaptiveCallAudioEngine engages digital Call Redirection!
            .setAudioSource(MediaRecorder.AudioSource.MIC)
            .setAudioRecordStateCallback(object : JavaAudioDeviceModule.AudioRecordStateCallback {
                override fun onWebRtcAudioRecordStart() {
                    if (digitalBridgeActive.get()) {
                        detachDefaultMicCaptureThread()
                    }
                }

                override fun onWebRtcAudioRecordStop() {}
            })
            .createAudioDeviceModule()

        // Keep JavaAudioDeviceModule's default speaker muted permanently; uplink audio goes exclusively
        // through AudioTrackSink -> AdaptiveCallAudioEngine (CallRedirection / TYPE_TELEPHONY).
        adm.setSpeakerMute(true)
        adm.setMicrophoneMute(true)
        bindWebRtcAudioRecordReflection(adm)

        audioDeviceModule = adm
        factory = PeerConnectionFactory.builder()
            .setAudioDeviceModule(adm)
            .createPeerConnectionFactory()

        Log.i(TAG, "PeerConnectionFactory initialized with direct SM8550 AdaptiveCallAudioEngine bridge")
    }

    private fun bindWebRtcAudioRecordReflection(adm: JavaAudioDeviceModule) {
        runCatching {
            val audioInputField = JavaAudioDeviceModule::class.java.getDeclaredField("audioInput").apply {
                isAccessible = true
            }
            val wrar = audioInputField.get(adm) ?: return
            val cls = wrar.javaClass
            admAudioInputObj = wrar
            byteBufferField = cls.getDeclaredField("byteBuffer").apply { isAccessible = true }
            nativeAudioRecordField = cls.getDeclaredField("nativeAudioRecord").apply { isAccessible = true }
            audioThreadField = cls.getDeclaredField("audioThread").apply { isAccessible = true }
            rawAudioRecordField = cls.getDeclaredField("audioRecord").apply { isAccessible = true }
            nativeDataIsRecordedMethod = cls.getDeclaredMethod(
                "nativeDataIsRecorded",
                Long::class.javaPrimitiveType,
                Int::class.javaPrimitiveType,
                Long::class.javaPrimitiveType
            ).apply { isAccessible = true }
        }.onFailure { err ->
            Log.e(TAG, "Failed binding WebRtcAudioRecord JNI handles: ${err.message}", err)
        }
    }

    /**
     * Stops WebRtcAudioRecord's default physical-mic capture loop (leaving the Thread reference non-null
     * so WebRtcAudioRecord.stopRecording() joins cleanly in 0ms) so AdaptiveCallAudioEngine is the sole
     * producer into WebRTC's direct JNI ByteBuffer.
     */
    private fun detachDefaultMicCaptureThread() {
        val wrar = admAudioInputObj ?: return
        runCatching {
            val threadObj = audioThreadField?.get(wrar) as? Thread
            if (threadObj != null && threadObj.isAlive) {
                val stopMethod = threadObj.javaClass.getDeclaredMethod("stopThread").apply {
                    isAccessible = true
                }
                stopMethod.invoke(threadObj)
                threadObj.join(300)
            }
            val micRecord = rawAudioRecordField?.get(wrar) as? android.media.AudioRecord
            if (micRecord?.recordingState == android.media.AudioRecord.RECORDSTATE_RECORDING) {
                micRecord.stop()
            }
            Log.i(TAG, "Detached default WebRtcAudioRecord mic thread; digital CallAudioTap now owns uplink")
        }.onFailure { err ->
            Log.w(TAG, "detachDefaultMicCaptureThread warning: ${err.message}")
        }
    }

    /**
     * Pushes a 20ms mono PCM16 frame captured from SM8550 baseband into WebRTC's 10ms JNI buffer.
     */
    private fun pushDigitalDownlinkPcm20msToWebRtc(pcm20ms: ByteArray) {
        if (!digitalBridgeActive.get()) return
        lastDownlinkRms = WavPcmToolkit.computeRms(pcm20ms)

        val wrar = admAudioInputObj ?: return
        val directBuf = byteBufferField?.get(wrar) as? ByteBuffer ?: return
        val nativePtr = nativeAudioRecordField?.getLong(wrar) ?: 0L
        val recordMethod = nativeDataIsRecordedMethod ?: return
        if (nativePtr == 0L) return

        val chunkBytes = directBuf.capacity() // 10ms = 960 bytes @ 48kHz (or 320 bytes @ 16kHz)
        if (chunkBytes <= 0 || pcm20ms.size < chunkBytes) return

        var offset = 0
        while (offset + chunkBytes <= pcm20ms.size && digitalBridgeActive.get()) {
            synchronized(directBuf) {
                directBuf.clear()
                directBuf.put(pcm20ms, offset, chunkBytes)
                directBuf.rewind()
                recordMethod.invoke(wrar, nativePtr, chunkBytes, System.nanoTime())
            }
            offset += chunkBytes
        }
    }

    fun updateTurnCredentials(creds: TurnCredentials) {
        latestTurnCreds = creds
    }

    @Synchronized
    fun prepareMutedStandbyOffer(callId: String, onOfferReady: (String) -> Unit) {
        ensureInitialized()
        closeActiveSession()

        currentCallId = callId
        val pc = buildPeerConnection(callId) ?: return
        peerConnection = pc

        localAudioTrack?.setEnabled(false)
        audioDeviceModule?.setMicrophoneMute(true)

        val constraints = MediaConstraints().apply {
            mandatory.add(MediaConstraints.KeyValuePair("OfferToReceiveAudio", "true"))
            mandatory.add(MediaConstraints.KeyValuePair("OfferToReceiveVideo", "false"))
        }

        pc.createOffer(object : SimpleSdpObserver("createStandbyOffer") {
            override fun onCreateSuccess(desc: SessionDescription) {
                val tuned = SessionDescription(desc.type, tuneOpusSdp(desc.description))
                pc.setLocalDescription(SimpleSdpObserver("setLocalStandbyOffer"), tuned)
                onOfferReady(tuned.description)
            }
        }, constraints)
    }

    @Synchronized
    fun acceptServerOffer(callId: String, sdpOffer: String, startMuted: Boolean = true) {
        ensureInitialized()
        if (currentCallId != callId || peerConnection == null) {
            closeActiveSession()
            currentCallId = callId
            peerConnection = buildPeerConnection(callId)
        }
        val pc = peerConnection ?: return

        localAudioTrack?.setEnabled(!startMuted)
        audioDeviceModule?.setMicrophoneMute(startMuted)

        val remote = SessionDescription(SessionDescription.Type.OFFER, sdpOffer)
        pc.setRemoteDescription(object : SimpleSdpObserver("setRemoteOffer") {
            override fun onSetSuccess() {
                remoteDescReady.set(true)
                flushQueuedIceCandidates(pc)
                pc.createAnswer(object : SimpleSdpObserver("createAnswer") {
                    override fun onCreateSuccess(desc: SessionDescription) {
                        val tuned = SessionDescription(desc.type, tuneOpusSdp(desc.description))
                        pc.setLocalDescription(SimpleSdpObserver("setLocalAnswer"), tuned)
                        onLocalSdpGenerated(callId, tuned, false)
                    }
                }, MediaConstraints())
            }
        }, remote)
    }

    @Synchronized
    fun acceptServerAnswer(callId: String, sdpAnswer: String) {
        if (currentCallId != callId) return
        val pc = peerConnection ?: return
        val remote = SessionDescription(SessionDescription.Type.ANSWER, sdpAnswer)
        pc.setRemoteDescription(object : SimpleSdpObserver("setRemoteAnswer") {
            override fun onSetSuccess() {
                remoteDescReady.set(true)
                flushQueuedIceCandidates(pc)
            }
        }, remote)
    }

    fun addRemoteIceCandidate(ice: RtcIce) {
        if (ice.callId != currentCallId) return
        val candidate = IceCandidate(
            ice.sdpMid.ifEmpty { "0" },
            ice.sdpMlineIndex,
            ice.candidate
        )
        val pc = peerConnection
        if (pc == null || !remoteDescReady.get()) {
            pendingIce.add(candidate)
            return
        }
        pc.addIceCandidate(candidate)
    }

    /**
     * Idempotently activates AdaptiveCallAudioEngine (Strategy A MODE_CALL_REDIRECT -> Strategy B TYPE_TELEPHONY)
     * for outbound early media (STATE_DIALING) and connected calls (STATE_ACTIVE).
     */
    @Synchronized
    fun activateDigitalCallAudio() {
        if (digitalBridgeActive.getAndSet(true)) return

        detachDefaultMicCaptureThread()
        audioDeviceModule?.setSpeakerMute(true)
        audioDeviceModule?.setMicrophoneMute(false)
        localAudioTrack?.setEnabled(true)

        val started = audioEngine.startCallBridge(gatewayConfig.sampleRateHz) { pcm20ms ->
            pushDigitalDownlinkPcm20msToWebRtc(pcm20ms)
        }
        if (!started) {
            Log.e(TAG, "AdaptiveCallAudioEngine failed to start digital call bridge")
        }
    }

    @Synchronized
    fun triggerIceRestart() {
        val callId = currentCallId ?: return
        val pc = peerConnection ?: return
        val constraints = MediaConstraints().apply {
            mandatory.add(MediaConstraints.KeyValuePair("IceRestart", "true"))
            mandatory.add(MediaConstraints.KeyValuePair("OfferToReceiveAudio", "true"))
        }
        pc.createOffer(object : SimpleSdpObserver("iceRestartOffer") {
            override fun onCreateSuccess(desc: SessionDescription) {
                val tuned = SessionDescription(desc.type, tuneOpusSdp(desc.description))
                pc.setLocalDescription(SimpleSdpObserver("setLocalIceRestartOffer"), tuned)
                onLocalSdpGenerated(callId, tuned, true)
            }
        }, constraints)
    }

    @Synchronized
    fun closeActiveSession() {
        digitalBridgeActive.set(false)
        remoteDescReady.set(false)
        pendingIce.clear()
        currentCallId = null

        audioEngine.stopCallBridge()

        runCatching { remoteAudioTrack?.removeSink(uplinkFrameAccumulator) }
        remoteAudioTrack = null

        runCatching { localAudioTrack?.setEnabled(false) }
        localAudioTrack?.dispose()
        localAudioTrack = null

        localAudioSource?.dispose()
        localAudioSource = null

        peerConnection?.close()
        peerConnection?.dispose()
        peerConnection = null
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
            continualGatheringPolicy = PeerConnection.ContinualGatheringPolicy.GATHER_CONTINUALLY
        }

        val pc = f.createPeerConnection(rtcConfig, object : PeerConnection.Observer {
            override fun onSignalingChange(state: PeerConnection.SignalingState?) {}
            override fun onIceConnectionChange(state: PeerConnection.IceConnectionState?) {
                Log.i(TAG, "ICE state ($callId): $state")
                if (state == PeerConnection.IceConnectionState.FAILED) {
                    triggerIceRestart()
                }
            }
            override fun onStandardizedIceConnectionChange(newState: PeerConnection.IceConnectionState?) {}
            override fun onConnectionChange(newState: PeerConnection.PeerConnectionState?) {}
            override fun onIceConnectionReceivingChange(receiving: Boolean) {}
            override fun onIceGatheringChange(state: PeerConnection.IceGatheringState?) {}
            override fun onIceCandidate(candidate: IceCandidate?) {
                if (candidate == null) return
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
                synchronized(this@WebRtcBridgeEngine) {
                    remoteAudioTrack?.removeSink(uplinkFrameAccumulator)
                    remoteAudioTrack = track
                    track.addSink(uplinkFrameAccumulator)
                }
                Log.i(TAG, "Attached AudioTrackSink for WebRTC -> SM8550 cellular uplink ($callId)")
            }
        }) ?: return null

        val audioConstraints = MediaConstraints().apply {
            mandatory.add(MediaConstraints.KeyValuePair("googEchoCancellation", "false"))
            mandatory.add(MediaConstraints.KeyValuePair("googAutoGainControl", "false"))
            mandatory.add(MediaConstraints.KeyValuePair("googHighpassFilter", "false"))
            mandatory.add(MediaConstraints.KeyValuePair("googNoiseSuppression", "false"))
        }
        val source = f.createAudioSource(audioConstraints)
        val track = f.createAudioTrack("phb110-dl-$callId", source)
        localAudioSource = source
        localAudioTrack = track
        pc.addTrack(track, listOf("cellbridge-stream"))

        return pc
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
                "$prefix minptime=10;ptime=20;useinbandfec=1;usedtx=1;stereo=0;sprop-stereo=0;maxaveragebitrate=32000"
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

    companion object {
        private const val TAG = "WebRtcBridge"
    }
}
