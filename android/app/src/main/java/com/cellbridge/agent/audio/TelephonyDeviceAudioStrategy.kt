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

    @SuppressLint("MissingPermission")
    override fun start(sampleRateHz: Int, onDownlinkFrame: (ByteArray) -> Unit): Boolean {
        if (running.get()) return true

        val candidateRates = listOf(sampleRateHz, 48000, 16000).distinct()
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

            if (telephonyOut == null && telephonyIn == null) {
                Log.w(TAG, "No TYPE_TELEPHONY audio endpoints enumerated")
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

            val record = AudioRecord(
                MediaRecorder.AudioSource.VOICE_DOWNLINK,
                rate,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
                minRecBuf
            )
            if (record.state != AudioRecord.STATE_INITIALIZED) {
                record.release()
                return false
            }
            if (telephonyIn != null) {
                record.setPreferredDevice(telephonyIn)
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
                .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
                .build()

            if (track.state != AudioTrack.STATE_INITIALIZED) {
                record.release()
                track.release()
                return false
            }
            if (telephonyOut != null) {
                track.setPreferredDevice(telephonyOut)
            }

            if (!audioManager.isStreamMute(AudioManager.STREAM_VOICE_CALL)) {
                audioManager.adjustStreamVolume(
                    AudioManager.STREAM_VOICE_CALL,
                    AudioManager.ADJUST_MUTE,
                    0
                )
                wasVoiceStreamMutedByUs = true
            }

            record.startRecording()
            track.play()

            this.sampleRateHz = rate
            this.downlinkRecord = record
            this.uplinkTrack = track
            running.set(true)

            captureThread = thread(start = true, name = "CellBridge-Telephony-RX") {
                Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO)
                val frameBuf = ByteArray(frameBytes)
                while (running.get()) {
                    var offset = 0
                    while (offset < frameBytes && running.get()) {
                        val n = record.read(frameBuf, offset, frameBytes - offset)
                        if (n <= 0) break
                        offset += n
                    }
                    if (offset == frameBytes && running.get()) {
                        onDownlinkFrame(frameBuf.copyOf())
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
        val written = track.write(pcm20ms, 0, pcm20ms.size, AudioTrack.WRITE_BLOCKING)
        return written == pcm20ms.size
    }

    override fun stop() {
        running.set(false)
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
        }
    }

    companion object {
        private const val TAG = "TelephonyAudio"
    }
}
