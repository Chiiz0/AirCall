package com.cellbridge.agent.rtc

import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.MediaRecorder
import android.os.Process
import android.util.Log
import com.cellbridge.agent.CellBridgeApplication
import com.cellbridge.agent.audio.AdaptiveCallAudioEngine
import com.cellbridge.agent.audio.WavPcmToolkit
import com.cellbridge.agent.config.GatewayConfig
import com.cellbridge.agent.proto.v1.RtcIce
import com.cellbridge.agent.proto.v1.TurnCredentials
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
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
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ThreadFactory
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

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

    private val stateLock = Any()
    private val remoteTrackLock = Any()
    private val admJniLock = Any()
    private val remoteDescReady = AtomicBoolean(false)
    private val digitalBridgeActive = AtomicBoolean(false)
    private val admRecordingActive = AtomicBoolean(false)
    private val detachingDefaultMic = AtomicBoolean(false)
    private val bridgeFrames = AtomicLong()
    private val nonSilentBridgeFrames = AtomicLong()
    private val injectedChunks = AtomicLong()

    // Single persistent high-priority OS thread (`tid`) feeding AudioRecordJni::OnDataIsRecorded so libwebrtc's
    // C++ `RTC_DCHECK_RUN_ON(&race_checker_)` never aborts across strategy hot-swaps or call transitions.
    private val admJniExecutor = ThreadPoolExecutor(
        1,
        1,
        0L,
        TimeUnit.MILLISECONDS,
        LinkedBlockingQueue(24),
        ThreadFactory { r ->
            Thread({
                runCatching { Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO) }
                r.run()
            }, "AirCall-WebRtcADM").apply {
                isDaemon = true
                priority = Thread.MAX_PRIORITY
            }
        },
        ThreadPoolExecutor.DiscardOldestPolicy()
    )

    // Dedicated real-time uplink drain queue & thread so AudioTrack.WRITE_BLOCKING on Telephony Tx NEVER stalls
    // WebRTC's 10ms NetEq playout thread (preventing NetEq WSOLA time-stretching / robotic "电音" artifacts!).
    private val uplinkPcmQueue = ArrayBlockingQueue<ByteArray>(10)
    @Volatile
    private var nextDownlinkCaptureNs: Long = 0L

    init {
        Thread({
            runCatching { Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO) }
            while (true) {
                val frame = try {
                    uplinkPcmQueue.take()
                } catch (_: InterruptedException) {
                    break
                }
                if (digitalBridgeActive.get()) {
                    audioEngine.writeUplinkFrame(frame)
                }
            }
        }, "AirCall-UplinkTX").apply {
            isDaemon = true
            priority = Thread.MAX_PRIORITY
            start()
        }
    }
    private val pendingIce = CopyOnWriteArrayList<IceCandidate>()
    private val preSessionIceByCallId = java.util.concurrent.ConcurrentHashMap<String, CopyOnWriteArrayList<IceCandidate>>()
    private val recoveryScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private var disconnectedIceJob: Job? = null

    @Volatile
    private var lastIceRestartAtMs: Long = 0L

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
            val targetTapRate = audioEngine.activeSampleRateHz
            val target20msBytes = WavPcmToolkit.frameBytesForRate(targetTapRate)
            if (stagingBuffer.size != target20msBytes) {
                stagingBuffer = ByteArray(target20msBytes)
                stagedBytes = 0
            }

            val monoAtSrcRate = if (numberOfChannels == 1) {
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

            // Seamlessly resample (e.g. 48kHz -> 16kHz) if CallAudioTap engaged 16kHz fallback!
            val monoBytes = WavPcmToolkit.resamplePcm16Mono(monoAtSrcRate, sampleRate, targetTapRate)

            var srcOffset = 0
            while (srcOffset < monoBytes.size) {
                val space = stagingBuffer.size - stagedBytes
                val toCopy = minOf(space, monoBytes.size - srcOffset)
                System.arraycopy(monoBytes, srcOffset, stagingBuffer, stagedBytes, toCopy)
                stagedBytes += toCopy
                srcOffset += toCopy

                if (stagedBytes == stagingBuffer.size) {
                    val outFrame = stagingBuffer.copyOf()
                    if (!uplinkPcmQueue.offer(outFrame)) {
                        // Absorb clock drift between WebRTC AP clock and Qualcomm modem vocoder without blocking NetEq!
                        uplinkPcmQueue.poll()
                        uplinkPcmQueue.offer(outFrame)
                    }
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

        val dummyPlayoutAttrs = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
            .build()

        val adm = JavaAudioDeviceModule.builder(context.applicationContext)
            // Pure digital capture has zero physical speaker-to-mic acoustic echo; keep AEC & NS off!
            .setUseHardwareAcousticEchoCanceler(false)
            .setUseHardwareNoiseSuppressor(false)
            .setUseStereoInput(false)
            .setUseStereoOutput(false)
            .setEnableVolumeLogger(false)
            .setAudioAttributes(dummyPlayoutAttrs)
            // The modem rate can change during fallback. Keep the ADM at 10 ms / 480 mono samples.
            .setSampleRate(ADM_SAMPLE_RATE_HZ)
            .setAudioFormat(AudioFormat.ENCODING_PCM_16BIT)
            .setAudioSource(MediaRecorder.AudioSource.MIC)
            .setAudioRecordErrorCallback(object : JavaAudioDeviceModule.AudioRecordErrorCallback {
                override fun onWebRtcAudioRecordInitError(errorMessage: String) = failAdm("init")

                override fun onWebRtcAudioRecordStartError(
                    errorCode: JavaAudioDeviceModule.AudioRecordStartErrorCode,
                    errorMessage: String
                ) = failAdm("start $errorCode")

                override fun onWebRtcAudioRecordError(errorMessage: String) = failAdm("record")
            })
            .setAudioRecordStateCallback(object : JavaAudioDeviceModule.AudioRecordStateCallback {
                override fun onWebRtcAudioRecordStart() {
                    // In stream-webrtc 1.3.10 this runs on AudioRecordThread after its recording-state
                    // assertion and before its first read. Stopping the recorder earlier races that assertion.
                    val detached = runCatching {
                        val thread = Thread.currentThread()
                        check(audioThreadField?.get(admAudioInputObj) === thread)
                        thread.javaClass.getDeclaredMethod("stopThread").apply { isAccessible = true }.invoke(thread)
                    }.isSuccess
                    detachingDefaultMic.set(detached)
                    if (!detached || nativeDataIsRecordedMethod == null) {
                        failAdm("mic detach or missing JNI binding")
                        return
                    }
                    synchronized(admJniLock) {
                        if (currentCallId == null) return
                        admRecordingActive.set(true)
                    }
                    Log.i(TAG, "WebRtcAudioRecord JNI recording active (physical MIC detached)")
                }

                override fun onWebRtcAudioRecordStop() {
                    // stopThread() exits the Java mic loop only. The native recorder still accepts PCM.
                    if (detachingDefaultMic.getAndSet(false)) return
                    synchronized(admJniLock) {
                        admRecordingActive.set(false)
                    }
                    Log.i(TAG, "WebRtcAudioRecord JNI recording stopped")
                }
            })
            .createAudioDeviceModule()

        // The Java mute applies only to the default mic read loop, never to our direct JNI writes.
        // Keep both physical paths muted even when a reflection hook is unavailable.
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

    private fun failAdm(stage: String) {
        admRecordingActive.set(false)
        Log.e(TAG, "ADM recording unavailable ($stage)")
    }

    /**
     * Pushes a 20ms mono PCM16 frame captured from SM8550 baseband into WebRTC's 10ms JNI buffer,
     * automatically upsampling (e.g. 16kHz -> 48kHz) if CallAudioTap engaged fallback sample rate.
     */
    private fun pushDigitalDownlinkPcm20msToWebRtc(pcm20ms: ByteArray) {
        if (!digitalBridgeActive.get()) return
        lastDownlinkRms = WavPcmToolkit.computeRms(pcm20ms)
        // Includes synthetic ringback during alerting. This measures the bridge input, not raw modem RX.
        if (lastDownlinkRms > 0.00045) nonSilentBridgeFrames.incrementAndGet()
        val frames = bridgeFrames.incrementAndGet()
        if (frames == 1L || frames % 250L == 0L) {
            Log.i(TAG, "Bridge rx20ms=$frames nonSilent=${nonSilentBridgeFrames.get()} " +
                "adm=${admRecordingActive.get()} jni10ms=${injectedChunks.get()}")
        }
        if (!admRecordingActive.get()) return

        // A new tap can deliver its first frame before activeTap is swapped. Use the exact
        // 20 ms mono PCM16 frame length to identify the producer's rate even during that handoff.
        val srcRate = pcm20ms.size / 2 * (1000 / WavPcmToolkit.FRAME_DURATION_MS)
        val dstRate = ADM_SAMPLE_RATE_HZ
        val frameCopy = pcm20ms.copyOf()

        admJniExecutor.execute {
            if (!digitalBridgeActive.get() || !admRecordingActive.get()) return@execute
            val resampled = if (srcRate == dstRate) {
                frameCopy
            } else {
                WavPcmToolkit.resamplePcm16Mono(
                    pcm16Le = frameCopy,
                    srcRateHz = srcRate,
                    dstRateHz = dstRate
                )
            }

            synchronized(admJniLock) {
                if (!digitalBridgeActive.get() || !admRecordingActive.get()) return@execute
                val wrar = admAudioInputObj ?: return@execute
                // WebRtcAudioRecord.stopRecording() nulls out both `audioThread` and `audioRecord` when C++
                // AudioRecordJni::StopRecording() tears down the native recorder.
                if (audioThreadField?.get(wrar) == null || rawAudioRecordField?.get(wrar) == null) return@execute
                val directBuf = byteBufferField?.get(wrar) as? ByteBuffer ?: return@execute
                val nativePtr = nativeAudioRecordField?.getLong(wrar) ?: 0L
                val recordMethod = nativeDataIsRecordedMethod ?: return@execute
                if (nativePtr == 0L) return@execute

                val chunkBytes = directBuf.capacity()
                if (chunkBytes != ADM_SAMPLE_RATE_HZ / 100 * 2 || resampled.size != 2 * chunkBytes) {
                    failAdm("unexpected frame size: 10ms=$chunkBytes 20ms=${resampled.size}")
                    return@execute
                }

                // Pace monotonic 10ms capture timestamps so splitting a 20ms frame into two 10ms JNI slices
                // never injects artificial +-10ms sawtooth clock jitter into WebRTC's Opus packetizer.
                val stepNs = 10_000_000L
                val chunksCount = resampled.size / chunkBytes
                val nowNs = System.nanoTime()
                var baseTs = nextDownlinkCaptureNs
                if (baseTs == 0L || kotlin.math.abs(nowNs - baseTs) > 80_000_000L) {
                    baseTs = nowNs - (chunksCount - 1) * stepNs
                }

                var offset = 0
                var chunkIdx = 0
                while (offset + chunkBytes <= resampled.size && digitalBridgeActive.get() && admRecordingActive.get()) {
                    directBuf.clear()
                    directBuf.put(resampled, offset, chunkBytes)
                    directBuf.rewind()
                    val ts = baseTs + chunkIdx * stepNs
                    try {
                        recordMethod.invoke(wrar, nativePtr, chunkBytes, ts)
                    } catch (e: ReflectiveOperationException) {
                        failAdm("JNI ${e.javaClass.simpleName}")
                        return@execute
                    }
                    if (injectedChunks.incrementAndGet() == 1L) {
                        Log.i(TAG, "First digital JNI injection srcHz=$srcRate admHz=$dstRate")
                    }
                    offset += chunkBytes
                    chunkIdx++
                }
                nextDownlinkCaptureNs = baseTs + chunksCount * stepNs
            }
        }
    }

    fun updateTurnCredentials(creds: TurnCredentials) {
        latestTurnCreds = creds
    }

    fun prepareMutedStandbyOffer(callId: String, onOfferReady: (String) -> Unit) {
        ensureInitialized()
        closeActiveSession()

        val pc = buildPeerConnection(callId) ?: return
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
                    Log.i(TAG, "Dropping stale standby SDP offer for already-closed call $callId")
                    return
                }
                val tuned = SessionDescription(desc.type, tuneOpusSdp(desc.description))
                pc.setLocalDescription(SimpleSdpObserver("setLocalStandbyOffer"), tuned)
                onOfferReady(tuned.description)
            }
        }, constraints)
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
        audioEngine.notifyCallConnected(callConnected)
        if (audioEngine.isPhase0ProbeRunning) return false
        if (digitalBridgeActive.get() && audioEngine.isCallAudioActive) return true
        digitalBridgeActive.set(true)

        setTrackEnabled(synchronized(stateLock) { localAudioTrack }, true)

        val started = audioEngine.startCallBridge(gatewayConfig.sampleRateHz) { pcm20ms ->
            pushDigitalDownlinkPcm20msToWebRtc(pcm20ms)
        }
        if (!started) {
            digitalBridgeActive.set(false)
            uplinkPcmQueue.clear()
            nextDownlinkCaptureNs = 0L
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

    fun closeActiveSession() {
        val oldPc: PeerConnection?
        val oldTrack: AudioTrack?
        val oldSrc: AudioSource?
        digitalBridgeActive.set(false)
        uplinkPcmQueue.clear()
        synchronized(admJniLock) {
            admRecordingActive.set(false)
            admJniExecutor.queue.clear()
            nextDownlinkCaptureNs = 0L
            bridgeFrames.set(0L)
            nonSilentBridgeFrames.set(0L)
            injectedChunks.set(0L)
            lastDownlinkRms = 0.0
        }
        synchronized(stateLock) {
            disconnectedIceJob?.cancel()
            disconnectedIceJob = null
            lastIceRestartAtMs = 0L
            digitalBridgeActive.set(false)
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

        val oldRemote = synchronized(remoteTrackLock) {
            val r = remoteAudioTrack
            remoteAudioTrack = null
            r
        }

        if (!audioEngine.isPhase0ProbeRunning) {
            audioEngine.stopCallBridge()
        }

        runCatching { oldRemote?.removeSink(uplinkFrameAccumulator) }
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
            continualGatheringPolicy = PeerConnection.ContinualGatheringPolicy.GATHER_CONTINUALLY
        }

        val pc = f.createPeerConnection(rtcConfig, object : PeerConnection.Observer {
            override fun onSignalingChange(state: PeerConnection.SignalingState?) {}
            override fun onIceConnectionChange(state: PeerConnection.IceConnectionState?) {
                if (currentCallId != callId) return
                Log.i(TAG, "ICE state ($callId): $state")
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
                synchronized(remoteTrackLock) {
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

        // Sample only the start of the call. JNI input counts alone cannot tell
        // us whether the encoder sent packets or whether the relay received them.
        recoveryScope.launch {
            repeat(12) {
                delay(2_000L)
                synchronized(pc) {
                    if (synchronized(stateLock) { peerConnection !== pc }) return@launch
                    pc.getStats { report ->
                        if (currentCallId != callId) return@getStats
                        val stats = report.statsMap.values
                        val sent = stats.firstOrNull { it.type == "outbound-rtp" }?.members
                        val incoming = stats.firstOrNull { it.type == "inbound-rtp" }?.members
                        val remote = stats.firstOrNull { it.type == "remote-inbound-rtp" }?.members
                        Log.i(TAG, "RTP outbound=${sent?.get("packetsSent")} bytes=${sent?.get("bytesSent")} " +
                            "inbound=${incoming?.get("packetsReceived")} remoteLost=${remote?.get("packetsLost")}")
                    }
                }
            }
        }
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
     * JavaAudioDeviceModule WebRtcAudioRecord JNI reflection hooks, and Opus 48kHz SDP generation.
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

        val jniHooked = admAudioInputObj != null &&
            byteBufferField != null &&
            nativeAudioRecordField != null &&
            audioThreadField != null &&
            rawAudioRecordField != null &&
            nativeDataIsRecordedMethod != null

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
            "webrtc_adm_jni_hooked" to jniHooked.toString(),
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
