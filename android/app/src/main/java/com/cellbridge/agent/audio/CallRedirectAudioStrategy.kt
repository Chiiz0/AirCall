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
 * Strategy A (Primary): Android 13+ Call Redirection digital audio bridge for Qualcomm SM8550.
 * Uses AudioManager.MODE_CALL_REDIRECT (5) and AudioAttributes.Builder.setForCallRedirection()
 * so AudioPolicyService routes cellular voice digitally while disconnecting physical handset transducers.
 */
class CallRedirectAudioStrategy(context: Context) : CallAudioTap {

    private val audioManager = context.getSystemService(AudioManager::class.java)

    override val strategyName: String = "MODE_CALL_REDIRECT"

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

    @Volatile
    var consecutiveReadErrors: Int = 0
        private set

    @SuppressLint("MissingPermission")
    override fun start(sampleRateHz: Int, onDownlinkFrame: (ByteArray) -> Unit): Boolean {
        if (running.get()) return true
        CellBridgeApplication.unlockHiddenApis()

        val candidateRates = listOf(sampleRateHz, 48000, 16000).distinct()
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

            val record = buildCallRedirectRecord(rate, minRecBuf) ?: return false
            if (record.state != AudioRecord.STATE_INITIALIZED) {
                record.release()
                return false
            }

            val track = buildCallRedirectTrack(rate, minPlayBuf)
            if (track.state != AudioTrack.STATE_INITIALIZED) {
                record.release()
                track.release()
                return false
            }

            previousAudioMode = audioManager.mode
            audioManager.mode = MODE_CALL_REDIRECT
            if (audioManager.mode != MODE_CALL_REDIRECT) {
                Log.w(TAG, "Firmware rejected MODE_CALL_REDIRECT (actual mode=${audioManager.mode})")
                record.release()
                track.release()
                return false
            }

            record.startRecording()
            if (record.recordingState != AudioRecord.RECORDSTATE_RECORDING) {
                audioManager.mode = previousAudioMode
                record.release()
                track.release()
                return false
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
        try {
            captureThread?.join(400)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
        } finally {
            captureThread = null
            runCatching {
                downlinkRecord?.stop()
                downlinkRecord?.release()
            }
            downlinkRecord = null

            runCatching {
                uplinkTrack?.pause()
                uplinkTrack?.flush()
                uplinkTrack?.stop()
                uplinkTrack?.release()
            }
            uplinkTrack = null

            if (wasRunning || audioManager.mode == MODE_CALL_REDIRECT) {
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
                applyCallRedirectionFlag(attrBuilder)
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

    private fun buildCallRedirectTrack(rate: Int, bufferBytes: Int): AudioTrack {
        val attrBuilder = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
        applyCallRedirectionFlag(attrBuilder)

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

    private fun applyCallRedirectionFlag(builder: AudioAttributes.Builder) {
        runCatching {
            val m = AudioAttributes.Builder::class.java.getDeclaredMethod("setForCallRedirection")
            m.isAccessible = true
            m.invoke(builder)
        }.onFailure {
            Log.w(TAG, "setForCallRedirection reflection unavailable: ${it.message}")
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
