package com.cellbridge.agent.audio

import android.annotation.SuppressLint
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.os.Process
import android.util.Log
import com.cellbridge.agent.CellBridgeApplication
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import kotlin.concurrent.thread

/**
 * Strategy A (Primary): Android 13+ Call Redirection digital audio bridge across Qualcomm AudioReach,
 * MediaTek Dimensity, Google Tensor, and Samsung Exynos HALs.
 * Uses AudioManager.MODE_CALL_REDIRECT (5) and AudioAttributes.Builder.setForCallRedirection()
 * so AudioPolicyService routes cellular voice digitally while disconnecting physical handset transducers.
 *
 * Key Android 13-16 AudioService / AudioPolicyManager invariants handled here:
 * 1. `AudioManager.setMode(MODE_CALL_REDIRECT)` posts asynchronously to `AudioService`'s `AudioHandler`,
 *    where `IAudioPolicyService::setPhoneState(5)` takes 350-800ms on Qualcomm SM8550 AudioReach HALs.
 *    Opening `AudioRecord`/`AudioTrack` before `OnModeChangedListener(MODE_CALL_REDIRECT)` fires causes
 *    `AudioPolicyManager` to evaluate routes under `MODE_IN_CALL` (binding AudioTrack to `EARPIECE`
 *    instead of `TELEPHONY_TX` and yielding silent downlink reads). We synchronize explicitly on
 *    `OnModeChangedListener` and verify `routedDevice == TYPE_TELEPHONY`.
 * 2. Avoids `PERFORMANCE_MODE_LOW_LATENCY` (`FLAG_LOW_LATENCY` -> `AUDIO_OUTPUT_FLAG_FAST`) because
 *    hardware `voice_tx` / `incall_music_uplink` mixPorts do not declare `FAST` output flags.
 * 3. Guards continuously against `Telecom` (`system_server`) re-asserting `MODE_IN_CALL` mid-call
 *    (e.g. during `STATE_DIALING -> STATE_ACTIVE`), immediately restoring `MODE_CALL_REDIRECT`.
 */
class CallRedirectAudioStrategy(
    private val appContext: Context,
    private val allowInCallModeCompat: Boolean = false
) : CallAudioTap {

    private val audioManager = appContext.getSystemService(AudioManager::class.java)
    private val modeListenerExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "CellBridge-ModeGuard").apply { isDaemon = true }
    }

    override val strategyName: String =
        if (allowInCallModeCompat) "INCALL_REDIRECT_COMPAT" else "MODE_CALL_REDIRECT"

    @Volatile
    override var sampleRateHz: Int = 48000
        private set

    private val running = AtomicBoolean(false)
    private val rebuilding = AtomicBoolean(false)
    override val isRunning: Boolean
        get() = running.get()

    @Volatile
    private var downlinkRecord: AudioRecord? = null

    @Volatile
    private var uplinkTrack: AudioTrack? = null

    private var captureThread: Thread? = null
    private var modeGuardListener: AudioManager.OnModeChangedListener? = null
    private var volumeGuardReceiver: BroadcastReceiver? = null
    private var activeDownlinkCallback: ((ByteArray) -> Unit)? = null
    private var previousAudioMode: Int = AudioManager.MODE_NORMAL
    private var mutedVoiceStreamCompat: Boolean = false
    private var mutedMicCompat: Boolean = false

    val uplinkFramesWritten = AtomicLong(0L)

    @Volatile
    override var consecutiveReadErrors: Int = 0
        private set

    val isRoutedToTelephony: Boolean
        get() = running.get() && (
            downlinkRecord?.routedDevice?.type == AudioDeviceInfo.TYPE_TELEPHONY ||
                uplinkTrack?.routedDevice?.type == AudioDeviceInfo.TYPE_TELEPHONY
            )

    val routedSummary: String
        get() {
            val rx = downlinkRecord?.routedDevice
            val tx = uplinkTrack?.routedDevice
            return "rx=${rx?.type ?: -1}(${rx?.productName ?: "none"}),tx=${tx?.type ?: -1}(${tx?.productName ?: "none"}),mode=${audioManager.mode}"
        }

    @SuppressLint("MissingPermission")
    override fun start(sampleRateHz: Int, onDownlinkFrame: (ByteArray) -> Unit): Boolean {
        if (running.get()) {
            ensureRedirectModeAndRouting()
            return true
        }
        CellBridgeApplication.unlockHiddenApis()
        activeDownlinkCallback = onDownlinkFrame
        val currentMode = audioManager.mode
        if (currentMode != MODE_CALL_REDIRECT) {
            previousAudioMode = currentMode
        }

        if (!allowInCallModeCompat) {
            if (!commitCallRedirectMode(waitTimeoutMs = 1_250L)) {
                Log.w(TAG, "Firmware rejected MODE_CALL_REDIRECT (actual mode=${audioManager.mode})")
                return false
            }
        } else if (audioManager.mode != MODE_CALL_REDIRECT && audioManager.mode != AudioManager.MODE_IN_CALL) {
            runCatching { audioManager.mode = AudioManager.MODE_IN_CALL }
        }

        val candidateRates = listOf(sampleRateHz, 48000, 16000, 32000, 8000).distinct()
        for (rate in candidateRates) {
            if (tryStartWithRate(rate, onDownlinkFrame)) {
                if (!allowInCallModeCompat) {
                    registerContinuousModeGuard()
                }
                registerVoiceStreamMuteGuard()
                return true
            }
        }
        stop()
        return false
    }

    /**
     * Requests `MODE_CALL_REDIRECT` and waits for `AudioService` + `AudioPolicyManager::setPhoneState(5)`
     * to finish committing in `audioserver` (`OnModeChangedListener` fires strictly after `AudioSystem.setPhoneState`).
     */
    private fun commitCallRedirectMode(waitTimeoutMs: Long): Boolean {
        val latch = CountDownLatch(1)
        val listener = AudioManager.OnModeChangedListener { newMode ->
            if (newMode == MODE_CALL_REDIRECT) {
                latch.countDown()
            }
        }
        val wasAlreadyRedirect = (audioManager.mode == MODE_CALL_REDIRECT)
        runCatching { audioManager.addOnModeChangedListener(modeListenerExecutor, listener) }
        return try {
            audioManager.mode = MODE_CALL_REDIRECT
            if (!wasAlreadyRedirect) {
                val committed = latch.await(waitTimeoutMs, TimeUnit.MILLISECONDS)
                if (!committed && audioManager.mode != MODE_CALL_REDIRECT) {
                    // Retry once in case Telecom concurrently set MODE_IN_CALL during call setup
                    audioManager.mode = MODE_CALL_REDIRECT
                    latch.await(600L, TimeUnit.MILLISECONDS)
                }
            } else {
                // Even if Java AudioManager already reports 5 from an in-flight setMode, give audioserver a short settle window
                latch.await(180L, TimeUnit.MILLISECONDS)
            }
            audioManager.mode == MODE_CALL_REDIRECT
        } finally {
            runCatching { audioManager.removeOnModeChangedListener(listener) }
        }
    }

    private fun registerContinuousModeGuard() {
        unregisterContinuousModeGuard()
        val guard = AudioManager.OnModeChangedListener { newMode ->
            if (!running.get() || allowInCallModeCompat) return@OnModeChangedListener
            if (newMode != MODE_CALL_REDIRECT) {
                Log.w(TAG, "Audio mode stolen by system (mode=$newMode); immediately re-asserting MODE_CALL_REDIRECT")
                ensureRedirectModeAndRouting()
            }
        }
        modeGuardListener = guard
        runCatching { audioManager.addOnModeChangedListener(modeListenerExecutor, guard) }
    }

    private fun unregisterContinuousModeGuard() {
        modeGuardListener?.let { listener ->
            runCatching { audioManager.removeOnModeChangedListener(listener) }
        }
        modeGuardListener = null
    }

    private fun enforceVoiceStreamMuted() {
        if (!audioManager.isStreamMute(AudioManager.STREAM_VOICE_CALL)) {
            runCatching {
                audioManager.adjustStreamVolume(AudioManager.STREAM_VOICE_CALL, AudioManager.ADJUST_MUTE, 0)
                mutedVoiceStreamCompat = true
            }
        }
    }

    private fun registerVoiceStreamMuteGuard() {
        unregisterVoiceStreamMuteGuard()
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                if (!running.get() || intent?.action != VOLUME_CHANGED_ACTION) return
                val streamType = intent.getIntExtra(EXTRA_VOLUME_STREAM_TYPE, -1)
                if (streamType == AudioManager.STREAM_VOICE_CALL &&
                    !audioManager.isStreamMute(AudioManager.STREAM_VOICE_CALL)
                ) {
                    // Telecom resets STREAM_VOICE_CALL volume index (e.g. index=6) upon entering MODE_IN_CALL
                    // right before local RingbackPlayer ToneGenerator starts; re-mute immediately in <2ms!
                    enforceVoiceStreamMuted()
                }
            }
        }
        volumeGuardReceiver = receiver
        runCatching {
            appContext.registerReceiver(receiver, IntentFilter(VOLUME_CHANGED_ACTION), Context.RECEIVER_EXPORTED)
        }
    }

    private fun unregisterVoiceStreamMuteGuard() {
        volumeGuardReceiver?.let { r ->
            runCatching { appContext.unregisterReceiver(r) }
        }
        volumeGuardReceiver = null
    }

    /**
     * Invoked on `Call.STATE_ACTIVE` or whenever `Telecom` steals `MODE_IN_CALL`, ensuring `MODE_CALL_REDIRECT`
     * remains committed in `audioserver` and streams remain patched to `TYPE_TELEPHONY`.
     */
    fun ensureRedirectModeAndRouting() {
        if (!running.get() || allowInCallModeCompat) return
        modeListenerExecutor.execute {
            if (!running.get() || !rebuilding.compareAndSet(false, true)) return@execute
            try {
                if (audioManager.mode != MODE_CALL_REDIRECT) {
                    commitCallRedirectMode(waitTimeoutMs = 1_000L)
                }
                enforceVoiceStreamMuted()
                val rxType = downlinkRecord?.routedDevice?.type
                val txType = uplinkTrack?.routedDevice?.type
                if (rxType != AudioDeviceInfo.TYPE_TELEPHONY || txType != AudioDeviceInfo.TYPE_TELEPHONY) {
                    val cb = activeDownlinkCallback
                    val rate = sampleRateHz
                    if (cb != null && running.get()) {
                        Log.i(TAG, "Rebinding CallRedirect streams to TYPE_TELEPHONY after mode transition ($routedSummary)")
                        rebindStreamsInPlace(rate, cb)
                    }
                }
            } finally {
                rebuilding.set(false)
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun rebindStreamsInPlace(rate: Int, onDownlinkFrame: (ByteArray) -> Unit) {
        val frameBytes = WavPcmToolkit.frameBytesForRate(rate)
        val minRecBuf = AudioRecord.getMinBufferSize(
            rate,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT
        ).coerceAtLeast(frameBytes * 4)
        val minPlayBuf = AudioTrack.getMinBufferSize(
            rate,
            AudioFormat.CHANNEL_OUT_MONO,
            AudioFormat.ENCODING_PCM_16BIT
        ).coerceAtLeast(frameBytes * 4)

        val newRec = buildAndStartCallRedirectRecord(rate, minRecBuf) ?: return
        val newTrack = buildAndPlayCallRedirectTrack(rate, minPlayBuf)
        if (newTrack == null) {
            runCatching { newRec.stop() }
            newRec.release()
            return
        }

        val oldRec = downlinkRecord
        val oldTrack = uplinkTrack
        downlinkRecord = newRec
        uplinkTrack = newTrack
        consecutiveReadErrors = 0

        runCatching { oldRec?.stop() }
        runCatching { oldRec?.release() }
        runCatching {
            oldTrack?.pause()
            oldTrack?.flush()
            oldTrack?.stop()
            oldTrack?.release()
        }
        Log.i(TAG, "Rebound CallRedirect streams @ ${rate}Hz ($routedSummary)")
    }

    @SuppressLint("MissingPermission")
    private fun tryStartWithRate(rate: Int, onDownlinkFrame: (ByteArray) -> Unit): Boolean {
        return runCatching {
            val frameBytes = WavPcmToolkit.frameBytesForRate(rate)
            val minRecBuf = AudioRecord.getMinBufferSize(
                rate,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT
            ).coerceAtLeast(frameBytes * 4)

            val minPlayBuf = AudioTrack.getMinBufferSize(
                rate,
                AudioFormat.CHANNEL_OUT_MONO,
                AudioFormat.ENCODING_PCM_16BIT
            ).coerceAtLeast(frameBytes * 4)

            var record: AudioRecord? = null
            var track: AudioTrack? = null

            // Retry up to 3 short attempts if AudioPolicyManager is still completing setPhoneState(MODE_CALL_REDIRECT)
            for (attempt in 1..3) {
                if (!allowInCallModeCompat && audioManager.mode != MODE_CALL_REDIRECT) {
                    commitCallRedirectMode(waitTimeoutMs = 600L)
                }
                val candRec = buildAndStartCallRedirectRecord(rate, minRecBuf)
                val candTrack = if (candRec != null) buildAndPlayCallRedirectTrack(rate, minPlayBuf) else null
                if (candRec != null && candTrack != null) {
                    val rxTelephony = candRec.routedDevice?.type == AudioDeviceInfo.TYPE_TELEPHONY
                    val txTelephony = candTrack.routedDevice?.type == AudioDeviceInfo.TYPE_TELEPHONY
                    record = candRec
                    track = candTrack
                    if (rxTelephony && txTelephony || allowInCallModeCompat || attempt == 3) {
                        break
                    }
                    // AudioPolicyManager hasn't finished patching TELEPHONY_RX/TX yet; wait 160ms and re-open cleanly!
                    runCatching { candRec.stop(); candRec.release() }
                    runCatching { candTrack.pause(); candTrack.flush(); candTrack.stop(); candTrack.release() }
                    record = null
                    track = null
                    Thread.sleep(160L)
                } else {
                    runCatching { candRec?.stop(); candRec?.release() }
                    runCatching { candTrack?.stop(); candTrack?.release() }
                    if (attempt < 3) Thread.sleep(160L)
                }
            }

            val finalRec = record ?: return false
            val finalTrack = track ?: run {
                runCatching { finalRec.stop() }
                finalRec.release()
                return false
            }

            // Always mute physical handset/speaker STREAM_VOICE_CALL output even in Strategy A so Telecom's
            // local RingbackPlayer (ToneGenerator on STREAM_VOICE_CALL without FLAG_CALL_REDIRECTION) stays 100% silent
            // on OnePlus 11 during SIP 180 Ringing! (Hardware voice_tx / Telephony Tx operates at fixed 0dB unity gain.)
            if (!audioManager.isStreamMute(AudioManager.STREAM_VOICE_CALL)) {
                runCatching {
                    audioManager.adjustStreamVolume(AudioManager.STREAM_VOICE_CALL, AudioManager.ADJUST_MUTE, 0)
                    mutedVoiceStreamCompat = true
                }
            }
            if (allowInCallModeCompat) {
                if (!audioManager.isMicrophoneMute) {
                    runCatching {
                        audioManager.isMicrophoneMute = true
                        mutedMicCompat = true
                    }
                }
            }

            this.sampleRateHz = rate
            this.downlinkRecord = finalRec
            this.uplinkTrack = finalTrack
            this.consecutiveReadErrors = 0
            this.uplinkFramesWritten.set(0L)
            running.set(true)

            captureThread = thread(start = true, name = "CellBridge-CallRedirect-RX") {
                Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO)
                val frameBuf = ByteArray(frameBytes)
                while (running.get()) {
                    val activeRec = downlinkRecord
                    if (activeRec == null) {
                        runCatching { Thread.sleep(10L) }
                        continue
                    }
                    var offset = 0
                    while (offset < frameBytes && running.get()) {
                        val n = runCatching {
                            activeRec.read(frameBuf, offset, frameBytes - offset)
                        }.getOrDefault(-1)
                        if (n <= 0) {
                            // If streams are mid-rebind, avoid counting transient stop as a fatal error
                            if (!rebuilding.get()) {
                                consecutiveReadErrors++
                            }
                            break
                        }
                        consecutiveReadErrors = 0
                        offset += n
                    }
                    if (offset == frameBytes && running.get()) {
                        onDownlinkFrame(frameBuf.copyOf())
                    } else if (running.get()) {
                        if (consecutiveReadErrors >= 60) {
                            Log.e(TAG, "Strategy A stalled with $consecutiveReadErrors read errors; exiting capture loop")
                            break
                        }
                        runCatching { Thread.sleep(5L) }
                    }
                }
            }

            Log.i(TAG, "Started Strategy A ($strategyName) @ ${rate}Hz, frameBytes=$frameBytes ($routedSummary)")
            true
        }.getOrElse { err ->
            Log.w(TAG, "Strategy A start failed @ ${rate}Hz: ${err.message}")
            false
        }
    }

    override fun writeUplinkFrame(pcm20ms: ByteArray): Boolean {
        if (!running.get()) return false
        val track = uplinkTrack ?: return false
        val written = runCatching {
            track.write(pcm20ms, 0, pcm20ms.size, AudioTrack.WRITE_BLOCKING)
        }.getOrDefault(-1)
        if (written == pcm20ms.size) {
            uplinkFramesWritten.incrementAndGet()
            return true
        }
        return false
    }

    override fun stop() {
        val wasRunning = running.getAndSet(false)
        activeDownlinkCallback = null
        unregisterContinuousModeGuard()
        unregisterVoiceStreamMuteGuard()
        // Stop native AudioRecord/AudioTrack BEFORE joining captureThread so blocked JNI read/write unblocks in 0ms!
        runCatching { downlinkRecord?.stop() }
        runCatching {
            uplinkTrack?.pause()
            uplinkTrack?.flush()
            uplinkTrack?.stop()
        }
        try {
            captureThread?.join(400)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
        } finally {
            captureThread = null
            runCatching { downlinkRecord?.release() }
            downlinkRecord = null

            runCatching { uplinkTrack?.release() }
            uplinkTrack = null

            if (mutedVoiceStreamCompat) {
                mutedVoiceStreamCompat = false
                runCatching {
                    audioManager.adjustStreamVolume(AudioManager.STREAM_VOICE_CALL, AudioManager.ADJUST_UNMUTE, 0)
                }
            }
            if (mutedMicCompat) {
                mutedMicCompat = false
                runCatching {
                    audioManager.isMicrophoneMute = false
                }
            }
            if (wasRunning || audioManager.mode == MODE_CALL_REDIRECT ||
                (allowInCallModeCompat && audioManager.mode == AudioManager.MODE_IN_CALL)
            ) {
                runCatching {
                    audioManager.mode = AudioManager.MODE_NORMAL
                }
            }
        }
    }

    @SuppressLint("MissingPermission")
    private fun buildAndStartCallRedirectRecord(rate: Int, bufferBytes: Int): AudioRecord? {
        val format = AudioFormat.Builder()
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .setSampleRate(rate)
            .setChannelMask(AudioFormat.CHANNEL_IN_MONO)
            .build()

        val telephonyIn = audioManager
            .getDevices(AudioManager.GET_DEVICES_INPUTS)
            .firstOrNull { it.type == AudioDeviceInfo.TYPE_TELEPHONY }

        var fallbackInitialized: AudioRecord? = null

        // CRITICAL: Strictly prefer VOICE_DOWNLINK (3 = remote cellular RX ONLY) over VOICE_CALL (4 = UL+DL mix)!
        // Selecting VOICE_CALL mixes our own injected uplink voice back into the downlink stream, causing
        // ~180ms digital self-echo on iOS and triggering iOS VoiceProcessingIO NLP robotic distortion ("电音").
        // Never include VOICE_COMMUNICATION / MIC here so the physical handset microphone is never opened.
        for (preset in intArrayOf(
            MediaRecorder.AudioSource.VOICE_DOWNLINK,
            MediaRecorder.AudioSource.VOICE_CALL
        )) {
            val record = runCatching {
                val attrBuilder = AudioAttributes.Builder()
                if (!applyCallRedirectionFlag(attrBuilder)) return@runCatching null
                applyInternalCapturePreset(attrBuilder, preset)

                val recBuilder = AudioRecord.Builder()
                    .setAudioFormat(format)
                    .setBufferSizeInBytes(bufferBytes)

                val setAttr = AudioRecord.Builder::class.java.getDeclaredMethod(
                    "setAudioAttributes",
                    AudioAttributes::class.java
                )
                setAttr.isAccessible = true
                setAttr.invoke(recBuilder, attrBuilder.build())
                recBuilder.build()
            }.getOrNull()

            if (record != null && record.state == AudioRecord.STATE_INITIALIZED) {
                if (telephonyIn != null && record.routedDevice?.type != AudioDeviceInfo.TYPE_TELEPHONY) {
                    runCatching { record.setPreferredDevice(telephonyIn) }
                }
                val recordingOk = runCatching {
                    record.startRecording()
                    record.recordingState == AudioRecord.RECORDSTATE_RECORDING
                }.getOrDefault(false)

                if (recordingOk) {
                    if (record.routedDevice?.type == AudioDeviceInfo.TYPE_TELEPHONY) {
                        runCatching { fallbackInitialized?.stop(); fallbackInitialized?.release() }
                        return record
                    }
                    if (fallbackInitialized == null) {
                        fallbackInitialized = record
                        continue
                    }
                }
                runCatching { record.stop() }
            }
            record?.release()
        }
        return fallbackInitialized
    }

    private fun buildAndPlayCallRedirectTrack(rate: Int, bufferBytes: Int): AudioTrack? {
        val format = AudioFormat.Builder()
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .setSampleRate(rate)
            .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
            .build()

        val telephonyOut = audioManager
            .getDevices(AudioManager.GET_DEVICES_OUTPUTS)
            .firstOrNull { it.type == AudioDeviceInfo.TYPE_TELEPHONY }

        var fallbackTrack: AudioTrack? = null

        // Try USAGE_VOICE_COMMUNICATION (2) and USAGE_CALL_ASSISTANT (17) without PERFORMANCE_MODE_LOW_LATENCY
        // so AudioPolicyManager matches hardware `voice_tx` / `incall_music_uplink` mixPorts cleanly!
        for (usage in intArrayOf(AudioAttributes.USAGE_VOICE_COMMUNICATION, USAGE_CALL_ASSISTANT_SYSTEM)) {
            val track = runCatching {
                val attrBuilder = AudioAttributes.Builder()
                    .setUsage(usage)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                if (!applyCallRedirectionFlag(attrBuilder)) return@runCatching null

                AudioTrack.Builder()
                    .setAudioAttributes(attrBuilder.build())
                    .setAudioFormat(format)
                    .setBufferSizeInBytes(bufferBytes)
                    .setTransferMode(AudioTrack.MODE_STREAM)
                    .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_NONE)
                    .build()
            }.getOrNull()

            if (track != null && track.state == AudioTrack.STATE_INITIALIZED) {
                if (telephonyOut != null && track.routedDevice?.type != AudioDeviceInfo.TYPE_TELEPHONY) {
                    runCatching { track.setPreferredDevice(telephonyOut) }
                }
                val playOk = runCatching {
                    track.play()
                    track.playState == AudioTrack.PLAYSTATE_PLAYING
                }.getOrDefault(false)

                if (playOk) {
                    if (track.routedDevice?.type == AudioDeviceInfo.TYPE_TELEPHONY) {
                        runCatching {
                            fallbackTrack?.pause()
                            fallbackTrack?.flush()
                            fallbackTrack?.stop()
                            fallbackTrack?.release()
                        }
                        return track
                    }
                    if (fallbackTrack == null) {
                        fallbackTrack = track
                        continue
                    }
                }
                runCatching { track.stop() }
            }
            track?.release()
        }
        return fallbackTrack
    }

    private fun applyCallRedirectionFlag(builder: AudioAttributes.Builder): Boolean {
        return runCatching {
            val m = AudioAttributes.Builder::class.java.getDeclaredMethod("setForCallRedirection")
            m.isAccessible = true
            m.invoke(builder)
            true
        }.getOrElse {
            Log.w(TAG, "setForCallRedirection reflection unavailable: ${it.message}")
            false
        }
    }

    private fun applyInternalCapturePreset(builder: AudioAttributes.Builder, preset: Int) {
        runCatching {
            val m = AudioAttributes.Builder::class.java.getDeclaredMethod(
                "setInternalCapturePreset",
                Int::class.javaPrimitiveType
            )
            m.isAccessible = true
            m.invoke(builder, preset)
        }.onFailure {
            runCatching {
                val mPub = AudioAttributes.Builder::class.java.getDeclaredMethod(
                    "setCapturePreset",
                    Int::class.javaPrimitiveType
                )
                mPub.isAccessible = true
                mPub.invoke(builder, preset)
            }
        }
    }

    companion object {
        private const val TAG = "CallRedirectAudio"
        const val MODE_CALL_REDIRECT = 5 // AudioManager.MODE_CALL_REDIRECT (Android 13+)
        private const val USAGE_CALL_ASSISTANT_SYSTEM = 17 // AudioAttributes.USAGE_CALL_ASSISTANT (@SystemApi)
        private const val VOLUME_CHANGED_ACTION = "android.media.VOLUME_CHANGED_ACTION"
        private const val EXTRA_VOLUME_STREAM_TYPE = "android.media.EXTRA_VOLUME_STREAM_TYPE"
    }
}
