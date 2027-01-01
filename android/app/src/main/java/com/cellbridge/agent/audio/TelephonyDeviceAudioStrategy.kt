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
import android.os.SystemClock
import android.util.Log
import com.cellbridge.agent.hardware.DeviceProfile
import java.util.Timer
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread
import kotlin.concurrent.timer

/**
 * Strategy B (Fallback): Direct AudioDeviceInfo.TYPE_TELEPHONY device binding for customized ROM builds.
 * Routes uplink PCM frames to TYPE_TELEPHONY output, reads VOICE_DOWNLINK input, and mutes physical handset output.
 */
class TelephonyDeviceAudioStrategy internal constructor(
    private val context: Context,
    private val allowMixedProbe: Boolean = false,
    private val routes: CallRouteHealth = CallRouteHealth()
) : CallAudioTap {

    private val audioManager = context.getSystemService(AudioManager::class.java)

    override val strategyName: String = "TYPE_TELEPHONY"

    @Volatile
    override var sampleRateHz: Int = 48000
        private set

    private val running = AtomicBoolean(false)
    override val isRunning: Boolean
        get() = running.get()

    @Volatile
    private var downlinkRecord: AudioRecord? = null
    override val downlinkSource: Int?
        get() = downlinkRecord?.audioSource
    @Volatile private var uplinkTrack: AudioTrack? = null
    private var captureThread: Thread? = null
    private val rxLock = Any()
    private val recovery = TelephonyRxRecovery()
    private var readWatchdog: Timer? = null
    private var wasVoiceStreamMutedByUs: Boolean = false
    private var wasMicMutedByUs: Boolean = false
    private var protecting = false
    private val volumeGuard = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.getIntExtra("android.media.EXTRA_VOLUME_STREAM_TYPE", -1) == AudioManager.STREAM_VOICE_CALL) {
                synchronized(this@TelephonyDeviceAudioStrategy) {
                    if (protecting) muteVoiceOutput()
                }
            }
        }
    }

    // Telecom can restore the call volume on DIALING -> ACTIVE. Listen for
    // that change until the last RX/TX stream has been released.
    @Synchronized
    internal fun protectHandset() {
        if (!protecting) {
            protecting = true
            runCatching {
                val filter = IntentFilter("android.media.VOLUME_CHANGED_ACTION").apply {
                    addAction("android.media.STREAM_MUTE_CHANGED_ACTION")
                }
                context.registerReceiver(volumeGuard, filter, Context.RECEIVER_EXPORTED)
            }.onFailure { Log.w(TAG, "Voice volume guard unavailable", it) }
        }
        recheckHandsetMute()
    }

    // A delayed check cannot re-register the receiver or mute a later call.
    @Synchronized
    internal fun recheckHandsetMute() {
        if (!protecting) return
        muteVoiceOutput()
        runCatching {
            if (!audioManager.isMicrophoneMute) {
                audioManager.isMicrophoneMute = true
                wasMicMutedByUs = true
            }
        }
    }

    private fun muteVoiceOutput() {
        runCatching {
            if (!audioManager.isStreamMute(AudioManager.STREAM_VOICE_CALL)) {
                audioManager.adjustStreamVolume(AudioManager.STREAM_VOICE_CALL, AudioManager.ADJUST_MUTE, 0)
                wasVoiceStreamMutedByUs = true
            }
        }
    }

    override val consecutiveReadErrors: Int get() = recovery.consecutiveErrors

    @SuppressLint("MissingPermission")
    @Synchronized
    override fun start(sampleRateHz: Int, onDownlinkFrame: (ByteArray) -> Unit): Boolean {
        if (running.get()) return true

        val candidateRates = listOf(sampleRateHz, 16000, 48000, 32000, 8000).distinct()
        for (rate in candidateRates) {
            if (tryStart(rate, onDownlinkFrame, pinnedRecognition = false)) return true
        }
        if (CallRoutePolicy.allowPinnedRecognition(DeviceProfile.model)) {
            // Only after exhausting every VOICE_DOWNLINK format. A failed
            // preferred sample rate should not cause a microphone permission op.
            for (rate in candidateRates) {
                if (tryStart(rate, onDownlinkFrame, pinnedRecognition = true)) return true
            }
        }
        stop()
        return false
    }

    @SuppressLint("MissingPermission")
    private fun tryStart(rate: Int, onDownlinkFrame: (ByteArray) -> Unit, pinnedRecognition: Boolean): Boolean {
        return runCatching {
            val telephonyOut = audioManager
                .getDevices(AudioManager.GET_DEVICES_OUTPUTS)
                .firstOrNull { it.type == AudioDeviceInfo.TYPE_TELEPHONY }

            if (telephonyOut == null) {
                Log.w(TAG, "No TYPE_TELEPHONY output endpoint enumerated; refusing speaker leak")
                return false
            }

            // Protect before opening any fallback input or starting playback,
            // including explicit direct mode where A did not run beforehand.
            protectHandset()
            val frameBytes = WavPcmToolkit.frameBytesForRate(rate)
            val minPlayBuf = AudioTrack.getMinBufferSize(
                rate,
                AudioFormat.CHANNEL_OUT_MONO,
                AudioFormat.ENCODING_PCM_16BIT
            ).coerceAtLeast(frameBytes * 4)

            val record = openRx(rate, allowMixedProbe, pinnedRecognition) ?: return false

            val track = try {
                AudioTrack.Builder()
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
            } catch (error: Exception) {
                // A rejected TX format must not keep RX open during the next rate attempt.
                releaseRx(record)
                throw error
            }
            val routed = runCatching {
                track.state == AudioTrack.STATE_INITIALIZED && track.setPreferredDevice(telephonyOut) && run {
                    track.play()
                    track.routedDevice?.type == AudioDeviceInfo.TYPE_TELEPHONY
                }
            }.getOrDefault(false)
            if (!routed) {
                releaseRx(record)
                track.stopAndRelease()
                return false
            }

            protectHandset()
            this.sampleRateHz = rate
            this.downlinkRecord = record
            this.uplinkTrack = track
            running.set(true)
            startCapture(rate, onDownlinkFrame, pinnedRecognition)

            Log.i(TAG, "Started Strategy B ($strategyName) @ ${rate}Hz src=${record.audioSource}")
            true
        }.getOrElse { err ->
            if (running.get()) stop()
            Log.w(TAG, "Strategy B start failed @ ${rate}Hz: ${err.message}")
            false
        }
    }

    @SuppressLint("MissingPermission")
    private fun openRx(rate: Int, mixedProbe: Boolean, pinnedRecognition: Boolean): AudioRecord? {
        val input = audioManager.getDevices(AudioManager.GET_DEVICES_INPUTS)
            .firstOrNull { it.type == AudioDeviceInfo.TYPE_TELEPHONY }
        val bytes = AudioRecord.getMinBufferSize(rate, AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT).coerceAtLeast(WavPcmToolkit.frameBytesForRate(rate) * 4)
        val sources = buildList {
            if (pinnedRecognition) {
                if (input != null) add(MediaRecorder.AudioSource.VOICE_RECOGNITION)
            } else {
                add(MediaRecorder.AudioSource.VOICE_DOWNLINK)
                if (mixedProbe) add(MediaRecorder.AudioSource.VOICE_CALL)
            }
        }
        for (source in sources) {
            val record = runCatching {
                AudioRecord(source, rate, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, bytes)
            }.getOrNull() ?: continue
            val ready = runCatching {
                check(record.state == AudioRecord.STATE_INITIALIZED && record.audioSource == source)
                val pinned = input != null && runCatching { record.setPreferredDevice(input) }.getOrDefault(false)
                if (source == MediaRecorder.AudioSource.VOICE_RECOGNITION) check(pinned)
                record.startRecording()
                record.recordingState == AudioRecord.RECORDSTATE_RECORDING &&
                    record.audioSource == source && record.routedDevice?.type == AudioDeviceInfo.TYPE_TELEPHONY
            }.getOrDefault(false)
            if (ready) {
                routes.observeInput(record.audioSessionId)
                return record
            }
            releaseRx(record)
        }
        return null
    }

    private fun releaseRx(record: AudioRecord) {
        record.stopAndRelease()
    }

    private fun startCapture(rate: Int, onFrame: (ByteArray) -> Unit, pinnedRecognition: Boolean) {
        recovery.opened(SystemClock.elapsedRealtime())
        // A blocking read may never return an error. Only stop it here. The capture
        // thread owns the replacement so a read never races release during recovery.
        readWatchdog = timer("CellBridge-Telephony-RX-Watch", true, 500L, 500L) {
            synchronized(rxLock) {
                if (running.get() && recovery.stalled(SystemClock.elapsedRealtime())) {
                    runCatching { downlinkRecord?.stop() }
                }
            }
        }
        captureThread = thread(name = "CellBridge-Telephony-RX") {
            Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO)
            val frame = ByteArray(WavPcmToolkit.frameBytesForRate(rate))
            var offset = 0
            while (running.get()) {
                val rx = downlinkRecord
                if (rx == null) {
                    if (!waitForRetry(recovery.nextRetryDelayMs())) break
                    // Keep the live TX, mode and handset protection unchanged.
                    val next = routes.repair {
                        runCatching { openRx(rate, mixedProbe = false, pinnedRecognition = false) }.getOrNull()
                            ?: if (pinnedRecognition) {
                                runCatching { openRx(rate, mixedProbe = false, pinnedRecognition = true) }.getOrNull()
                            } else null
                    } ?: continue
                    synchronized(rxLock) {
                        if (running.get()) {
                            recovery.opened(SystemClock.elapsedRealtime())
                            downlinkRecord = next
                            Log.i(TAG, "Reopened Strategy B RX @ ${rate}Hz src=${next.audioSource}")
                        } else {
                            releaseRx(next)
                        }
                    }
                    continue
                }
                val n = runCatching { rx.read(frame, offset, frame.size - offset) }.getOrDefault(AudioRecord.ERROR)
                if (!running.get()) break
                // A vendor may move a previously pinned recognition stream
                // during a route change. Fail closed before forwarding its PCM.
                val routeLost = pinnedRecognition && rx.audioSource == MediaRecorder.AudioSource.VOICE_RECOGNITION &&
                    runCatching { rx.routedDevice?.type }.getOrNull() != AudioDeviceInfo.TYPE_TELEPHONY
                if (n > 0 && !routeLost) {
                    offset += n
                    if (offset == frame.size) {
                        recovery.frameReceived(SystemClock.elapsedRealtime())
                        onFrame(frame.copyOf())
                        offset = 0
                    }
                    continue
                }
                offset = 0
                if (recovery.shouldReopen(routeLost || n == AudioRecord.ERROR_DEAD_OBJECT, SystemClock.elapsedRealtime())) {
                    synchronized(rxLock) {
                        if (running.get() && downlinkRecord === rx) {
                            Log.w(TAG, "Strategy B RX stalled (read=$n errors=$consecutiveReadErrors)")
                            downlinkRecord = null
                            releaseRx(rx)
                        }
                    }
                } else if (!waitForRetry(5L)) break
            }
        }
    }

    private fun waitForRetry(ms: Long): Boolean = try {
        Thread.sleep(ms)
        running.get()
    } catch (_: InterruptedException) {
        false
    }

    override fun writeUplinkFrame(pcm20ms: ByteArray): Boolean {
        if (!running.get()) return false
        val track = uplinkTrack ?: return false
        val written = runCatching {
            track.write(pcm20ms, 0, pcm20ms.size, AudioTrack.WRITE_BLOCKING)
        }.getOrDefault(-1)
        return written == pcm20ms.size
    }

    @Synchronized
    override fun stop() {
        readWatchdog?.cancel()
        readWatchdog = null
        synchronized(rxLock) {
            running.set(false)
            runCatching { downlinkRecord?.stop() }
        }
        captureThread?.interrupt()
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

            if (protecting) {
                protecting = false
                runCatching { context.unregisterReceiver(volumeGuard) }
            }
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
