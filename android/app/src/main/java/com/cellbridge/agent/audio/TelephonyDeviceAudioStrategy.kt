package com.cellbridge.agent.audio

import android.annotation.SuppressLint
import android.content.Context
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.os.Process
import android.util.Log
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread

/**
 * Strategy B (Fallback): Direct AudioDeviceInfo.TYPE_TELEPHONY device binding for customized ROM builds.
 * Routes uplink PCM frames to TYPE_TELEPHONY output, reads VOICE_DOWNLINK input, and mutes physical handset output.
 */
class TelephonyDeviceAudioStrategy(context: Context) : CallAudioTap {

    private val audioManager = context.getSystemService(AudioManager::class.java)

    override val strategyName: String = "TYPE_TELEPHONY"

    @Volatile
    override var sampleRateHz: Int = 48000
        private set

    private val running = AtomicBoolean(false)
    override val isRunning: Boolean
        get() = running.get()

    private var downlinkRecord: AudioRecord? = null
    private var uplinkTrack: AudioTrack? = null
    private var captureThread: Thread? = null
    private var wasVoiceStreamMutedByUs: Boolean = false
    private var wasMicMutedByUs: Boolean = false

    @Volatile
    override var consecutiveReadErrors: Int = 0
        private set

    @SuppressLint("MissingPermission")
    override fun start(sampleRateHz: Int, onDownlinkFrame: (ByteArray) -> Unit): Boolean {
        if (running.get()) return true

        val candidateRates = listOf(sampleRateHz, 16000, 48000, 32000, 8000).distinct()
        for (rate in candidateRates) {
            if (tryStart(rate, onDownlinkFrame)) {
                return true
            }
        }
        stop()
        return false
    }

    @SuppressLint("MissingPermission")
    private fun tryStart(rate: Int, onDownlinkFrame: (ByteArray) -> Unit): Boolean {
        return runCatching {
            val telephonyOut = audioManager
                .getDevices(AudioManager.GET_DEVICES_OUTPUTS)
                .firstOrNull { it.type == AudioDeviceInfo.TYPE_TELEPHONY }

            val telephonyIn = audioManager
                .getDevices(AudioManager.GET_DEVICES_INPUTS)
                .firstOrNull { it.type == AudioDeviceInfo.TYPE_TELEPHONY }

            if (telephonyOut == null) {
                Log.w(TAG, "No TYPE_TELEPHONY output endpoint enumerated; refusing speaker leak")
                return false
            }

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

            // Try VOICE_DOWNLINK first, then VOICE_CALL (for Xiaomi/Samsung/MTK HALs); only allow VOICE_RECOGNITION when bound to telephonyIn.
            val candidateSources = buildList {
                add(MediaRecorder.AudioSource.VOICE_DOWNLINK)
                add(MediaRecorder.AudioSource.VOICE_CALL)
                if (telephonyIn != null) {
                    add(MediaRecorder.AudioSource.VOICE_RECOGNITION)
                }
            }
            var record: AudioRecord? = null
            for (src in candidateSources) {
                val candidate = runCatching {
                    AudioRecord(
                        src,
                        rate,
                        AudioFormat.CHANNEL_IN_MONO,
                        AudioFormat.ENCODING_PCM_16BIT,
                        minRecBuf
                    )
                }.getOrNull()
                if (candidate != null && candidate.state == AudioRecord.STATE_INITIALIZED) {
                    val pinned = telephonyIn != null &&
                        runCatching { candidate.setPreferredDevice(telephonyIn) }.getOrDefault(false)
                    if (!pinned && src == MediaRecorder.AudioSource.VOICE_RECOGNITION) {
                        candidate.release()
                        continue
                    }
                    val startedOk = runCatching {
                        candidate.startRecording()
                        candidate.recordingState == AudioRecord.RECORDSTATE_RECORDING
                    }.getOrDefault(false)
                    if (startedOk && candidate.routedDevice?.type == AudioDeviceInfo.TYPE_TELEPHONY) {
                        record = candidate
                        break
                    }
                    runCatching { candidate.stop() }
                }
                candidate?.release()
            }
            if (record == null) {
                return false
            }

            val track = AudioTrack.Builder()
                .setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                        .build()
                )
                .setAudioFormat(
                    AudioFormat.Builder()
                        .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                        .setSampleRate(rate)
                        .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                        .build()
                )
                .setBufferSizeInBytes(minPlayBuf)
                .setTransferMode(AudioTrack.MODE_STREAM)
                .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_NONE)
                .build()

            if (track.state != AudioTrack.STATE_INITIALIZED) {
                runCatching { record.stop() }
                record.release()
                track.release()
                return false
            }
            val routed = runCatching {
                track.setPreferredDevice(telephonyOut) && run {
                    track.play()
                    track.routedDevice?.type == AudioDeviceInfo.TYPE_TELEPHONY
                }
            }.getOrDefault(false)
            if (!routed) {
                runCatching { record.stop() }
                record.release()
                track.release()
                return false
            }

            if (!audioManager.isStreamMute(AudioManager.STREAM_VOICE_CALL)) {
                audioManager.adjustStreamVolume(
                    AudioManager.STREAM_VOICE_CALL,
                    AudioManager.ADJUST_MUTE,
                    0
                )
                wasVoiceStreamMutedByUs = true
            }
            if (!audioManager.isMicrophoneMute) {
                runCatching {
                    audioManager.isMicrophoneMute = true
                    wasMicMutedByUs = true
                }
            }

            this.sampleRateHz = rate
            this.downlinkRecord = record
            this.uplinkTrack = track
            this.consecutiveReadErrors = 0
            running.set(true)

            captureThread = thread(start = true, name = "CellBridge-Telephony-RX") {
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
                        if (consecutiveReadErrors >= 50) break
                        runCatching { Thread.sleep(5L) }
                    }
                }
            }

            Log.i(TAG, "Started Strategy B ($strategyName) @ ${rate}Hz")
            true
        }.getOrElse { err ->
            Log.w(TAG, "Strategy B start failed @ ${rate}Hz: ${err.message}")
            false
        }
    }

    override fun writeUplinkFrame(pcm20ms: ByteArray): Boolean {
        if (!running.get()) return false
        val track = uplinkTrack ?: return false
        val written = runCatching {
            track.write(pcm20ms, 0, pcm20ms.size, AudioTrack.WRITE_BLOCKING)
        }.getOrDefault(-1)
        return written == pcm20ms.size
    }

    override fun stop() {
        running.set(false)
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

            if (wasVoiceStreamMutedByUs) {
                wasVoiceStreamMutedByUs = false
                runCatching {
                    audioManager.adjustStreamVolume(
                        AudioManager.STREAM_VOICE_CALL,
                        AudioManager.ADJUST_UNMUTE,
                        0
                    )
                }
            }
            if (wasMicMutedByUs) {
                wasMicMutedByUs = false
                runCatching {
                    audioManager.isMicrophoneMute = false
                }
            }
        }
    }

    companion object {
        private const val TAG = "TelephonyAudio"
    }
}
