package com.cellbridge.agent.audio

import android.annotation.SuppressLint
import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.os.Process
import android.util.Log
import com.cellbridge.agent.CellBridgeApplication
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread

/**
 * Strategy A (Primary): Android 13+ Call Redirection digital audio bridge across Qualcomm AudioReach,
 * MediaTek Dimensity, Google Tensor, and Samsung Exynos HALs.
 * Uses AudioManager.MODE_CALL_REDIRECT (5) and AudioAttributes.Builder.setForCallRedirection()
 * so AudioPolicyService routes cellular voice digitally while disconnecting physical handset transducers.
 *
 * When [allowInCallModeCompat] is true (`INCALL_REDIRECT_COMPAT`, 3rd-tier fallback), permits native
 * `setForCallRedirection()` streams under `MODE_IN_CALL` on vendor ROMs whose Java `AudioManager.setMode(5)`
 * wrapper rejects `MODE_CALL_REDIRECT`, while explicitly muting physical voice stream & handset microphone.
 */
class CallRedirectAudioStrategy(
    context: Context,
    private val allowInCallModeCompat: Boolean = false
) : CallAudioTap {

    private val audioManager = context.getSystemService(AudioManager::class.java)

    override val strategyName: String =
        if (allowInCallModeCompat) "INCALL_REDIRECT_COMPAT" else "MODE_CALL_REDIRECT"

    @Volatile
    override var sampleRateHz: Int = 48000
        private set

    private val running = AtomicBoolean(false)
    override val isRunning: Boolean
        get() = running.get()

    private var downlinkRecord: AudioRecord? = null
    private var uplinkTrack: AudioTrack? = null
    private var captureThread: Thread? = null
    private var previousAudioMode: Int = AudioManager.MODE_NORMAL
    private var mutedVoiceStreamCompat: Boolean = false
    private var mutedMicCompat: Boolean = false

    @Volatile
    override var consecutiveReadErrors: Int = 0
        private set

    @SuppressLint("MissingPermission")
    override fun start(sampleRateHz: Int, onDownlinkFrame: (ByteArray) -> Unit): Boolean {
        if (running.get()) return true
        CellBridgeApplication.unlockHiddenApis()
        val currentMode = audioManager.mode
        if (currentMode != MODE_CALL_REDIRECT) {
            previousAudioMode = currentMode
        }

        val candidateRates = listOf(sampleRateHz, 48000, 32000, 16000, 8000).distinct()
        for (rate in candidateRates) {
            if (tryStartWithRate(rate, onDownlinkFrame)) {
                return true
            }
        }
        stop()
        return false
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

            // Switch to MODE_CALL_REDIRECT first so AudioPolicyService permits call redirection tracks even during STATE_DIALING.
            if (!allowInCallModeCompat) {
                audioManager.mode = MODE_CALL_REDIRECT
                if (audioManager.mode != MODE_CALL_REDIRECT) {
                    Log.w(TAG, "Firmware rejected MODE_CALL_REDIRECT (actual mode=${audioManager.mode})")
                    return false
                }
            } else {
                if (audioManager.mode != MODE_CALL_REDIRECT && audioManager.mode != AudioManager.MODE_IN_CALL) {
                    runCatching { audioManager.mode = AudioManager.MODE_IN_CALL }
                }
            }

            val record = buildCallRedirectRecord(rate, minRecBuf)
            if (record == null || record.state != AudioRecord.STATE_INITIALIZED) {
                record?.release()
                audioManager.mode = previousAudioMode
                return false
            }

            val track = buildCallRedirectTrack(rate, minPlayBuf)
            if (track == null || track.state != AudioTrack.STATE_INITIALIZED) {
                record.release()
                track?.release()
                audioManager.mode = previousAudioMode
                return false
            }

            record.startRecording()
            if (record.recordingState != AudioRecord.RECORDSTATE_RECORDING) {
                if (!allowInCallModeCompat) {
                    audioManager.mode = previousAudioMode
                }
                record.release()
                track.release()
                return false
            }
            if (allowInCallModeCompat) {
                if (!audioManager.isStreamMute(AudioManager.STREAM_VOICE_CALL)) {
                    runCatching {
                        audioManager.adjustStreamVolume(AudioManager.STREAM_VOICE_CALL, AudioManager.ADJUST_MUTE, 0)
                        mutedVoiceStreamCompat = true
                    }
                }
                if (!audioManager.isMicrophoneMute) {
                    runCatching {
                        audioManager.isMicrophoneMute = true
                        mutedMicCompat = true
                    }
                }
            }
            track.play()

            this.sampleRateHz = rate
            this.downlinkRecord = record
            this.uplinkTrack = track
            this.consecutiveReadErrors = 0
            running.set(true)

            captureThread = thread(start = true, name = "CellBridge-CallRedirect-RX") {
                Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO)
                val frameBuf = ByteArray(frameBytes)
                while (running.get()) {
                    var offset = 0
                    while (offset < frameBytes && running.get()) {
                        val n = record.read(frameBuf, offset, frameBytes - offset)
                        if (n <= 0) {
                            consecutiveReadErrors++
                            break
                        }
                        consecutiveReadErrors = 0
                        offset += n
                    }
                    if (offset == frameBytes && running.get()) {
                        onDownlinkFrame(frameBuf.copyOf())
                    } else if (running.get()) {
                        if (consecutiveReadErrors >= 50) {
                            Log.e(TAG, "Strategy A stalled with $consecutiveReadErrors read errors; exiting capture loop")
                            break
                        }
                        runCatching { Thread.sleep(5L) }
                    }
                }
            }

            Log.i(TAG, "Started Strategy A ($strategyName) @ ${rate}Hz, frameBytes=$frameBytes")
            true
        }.getOrElse { err ->
            Log.w(TAG, "Strategy A start failed @ ${rate}Hz: ${err.message}")
            false
        }
    }

    override fun writeUplinkFrame(pcm20ms: ByteArray): Boolean {
        if (!running.get()) return false
        val track = uplinkTrack ?: return false
        val written = track.write(pcm20ms, 0, pcm20ms.size, AudioTrack.WRITE_BLOCKING)
        return written == pcm20ms.size
    }

    override fun stop() {
        val wasRunning = running.getAndSet(false)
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
    private fun buildCallRedirectRecord(rate: Int, bufferBytes: Int): AudioRecord? {
        val format = AudioFormat.Builder()
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .setSampleRate(rate)
            .setChannelMask(AudioFormat.CHANNEL_IN_MONO)
            .build()

        // Try VOICE_DOWNLINK (3) first, then VOICE_CALL (4) with setForCallRedirection() enabled.
        for (preset in intArrayOf(MediaRecorder.AudioSource.VOICE_DOWNLINK, MediaRecorder.AudioSource.VOICE_CALL)) {
            val record = runCatching {
                val attrBuilder = AudioAttributes.Builder()
                if (!applyCallRedirectionFlag(attrBuilder)) return@runCatching null
                applyInternalCapturePreset(attrBuilder, preset)

                val recBuilder = AudioRecord.Builder()
                    .setAudioFormat(format)
                    .setBufferSizeInBytes(bufferBytes)

                // Invoke hidden AudioRecord.Builder.setAudioAttributes(AudioAttributes)
                val setAttr = AudioRecord.Builder::class.java.getDeclaredMethod(
                    "setAudioAttributes",
                    AudioAttributes::class.java
                )
                setAttr.isAccessible = true
                setAttr.invoke(recBuilder, attrBuilder.build())
                recBuilder.build()
            }.getOrNull()

            if (record != null && record.state == AudioRecord.STATE_INITIALIZED) {
                return record
            }
            record?.release()
        }
        return null
    }

    private fun buildCallRedirectTrack(rate: Int, bufferBytes: Int): AudioTrack? {
        val attrBuilder = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
        if (!applyCallRedirectionFlag(attrBuilder)) return null

        val format = AudioFormat.Builder()
            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
            .setSampleRate(rate)
            .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
            .build()

        return AudioTrack.Builder()
            .setAudioAttributes(attrBuilder.build())
            .setAudioFormat(format)
            .setBufferSizeInBytes(bufferBytes)
            .setTransferMode(AudioTrack.MODE_STREAM)
            .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
            .build()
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
    }
}
