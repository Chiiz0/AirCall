package com.cellbridge.agent.audio

import android.content.Context
import android.util.Log
import com.cellbridge.agent.config.GatewayConfig
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import java.io.File
import java.util.concurrent.atomic.AtomicLong

/**
 * Adaptive SM8550 digital call audio orchestrator:
 * - Prefers Strategy A (Android 13+ MODE_CALL_REDIRECT)
 * - Falls back automatically to Strategy B (AudioDeviceInfo.TYPE_TELEPHONY)
 * - Supports Phase 0 WAV capture/injection and Phase 3 health diagnostics.
 */
class AdaptiveCallAudioEngine(private val context: Context) {

    private val config = GatewayConfig(context)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    @Volatile
    private var activeTap: CallAudioTap? = null

    private var probeJob: Job? = null

    val activeStrategyName: String
        get() = activeTap?.strategyName ?: config.preferredAudioStrategy

    val activeSampleRateHz: Int
        get() = activeTap?.sampleRateHz ?: config.sampleRateHz

    val isCallAudioActive: Boolean
        get() = activeTap?.isRunning == true

    @Synchronized
    fun startCallBridge(
        preferredRateHz: Int = config.sampleRateHz,
        onDownlinkPcm20ms: (ByteArray) -> Unit
    ): Boolean {
        stopCallBridge()

        val preference = config.preferredAudioStrategy
        val candidates: List<CallAudioTap> = when (preference) {
            GatewayConfig.STRATEGY_CALL_REDIRECT -> listOf(CallRedirectAudioStrategy(context))
            GatewayConfig.STRATEGY_TELEPHONY_DEVICE -> listOf(TelephonyDeviceAudioStrategy(context))
            else -> listOf(
                CallRedirectAudioStrategy(context),
                TelephonyDeviceAudioStrategy(context)
            )
        }

        for (strategy in candidates) {
            if (strategy.start(preferredRateHz, onDownlinkPcm20ms)) {
                activeTap = strategy
                Log.i(TAG, "CallAudioTap active using ${strategy.strategyName} @ ${strategy.sampleRateHz}Hz")
                return true
            }
        }
        Log.e(TAG, "All digital CallAudioTap strategies failed to initialize")
        return false
    }

    fun writeUplinkFrame(pcm20ms: ByteArray): Boolean {
        return activeTap?.writeUplinkFrame(pcm20ms) ?: false
    }

    @Synchronized
    fun stopCallBridge() {
        probeJob?.cancel()
        probeJob = null
        activeTap?.stop()
        activeTap = null
    }

    /**
     * Phase 0 ADB Verification Probe:
     * Captures cellular downlink to [wavOutPath] while injecting [wavInPath] (or synthesized 440Hz tone)
     * into the cellular uplink for [durationSec] seconds.
     */
    fun startPhase0WavProbe(
        wavOutPath: String = "/data/local/tmp/downlink.wav",
        wavInPath: String = "/data/local/tmp/test_tone.wav",
        durationSec: Int = 15,
        onComplete: ((Boolean, String) -> Unit)? = null
    ) {
        stopCallBridge()
        val outFile = File(wavOutPath)
        val inFile = File(wavInPath)
        val capturedFrames = AtomicLong(0)
        var peakRms = 0.0

        val writer = runCatching {
            WavPcmToolkit.StreamingWavWriter(outFile, config.sampleRateHz)
        }.getOrElse { err ->
            Log.e(TAG, "Cannot open WAV output $wavOutPath: ${err.message}")
            onComplete?.invoke(false, "open wav error: ${err.message}")
            return
        }

        val started = startCallBridge(config.sampleRateHz) { frame ->
            writer.writePcm(frame)
            capturedFrames.incrementAndGet()
            val rms = WavPcmToolkit.computeRms(frame)
            if (rms > peakRms) peakRms = rms
        }

        if (!started) {
            runCatching { writer.close() }
            onComplete?.invoke(false, "failed to start CallAudioTap")
            return
        }

        val rate = activeSampleRateHz
        val preloadedFrames = WavPcmToolkit.readWavFrames(inFile, rate)

        probeJob = scope.launch {
            var idx = 0L
            val endMs = System.currentTimeMillis() + (durationSec.coerceIn(1, 120) * 1000L)
            try {
                while (isActive && System.currentTimeMillis() < endMs && isCallAudioActive) {
                    val txFrame = if (preloadedFrames.isNotEmpty()) {
                        preloadedFrames[(idx % preloadedFrames.size).toInt()]
                    } else {
                        WavPcmToolkit.generateSineFrame(rate, 440.0, idx)
                    }
                    writeUplinkFrame(txFrame)
                    idx++
                    delay(WavPcmToolkit.FRAME_DURATION_MS.toLong())
                }
            } finally {
                runCatching { writer.close() }
                val strat = activeStrategyName
                stopCallBridge()
                val summary = "strategy=$strat frames=${capturedFrames.get()} peakRms=${"%.4f".format(peakRms)} out=$wavOutPath"
                Log.i(TAG, "Phase 0 WAV probe finished: $summary")
                onComplete?.invoke(true, summary)
            }
        }
    }

    /**
     * Phase 3 remote diagnostic self-test invoked from iOS OnePlus 11 Monitor panel.
     */
    fun runDiagnosticSelfTest(): Map<String, String> {
        val t0 = System.nanoTime()
        val rate = config.sampleRateHz
        val testFrame = WavPcmToolkit.generateSineFrame(rate, 880.0, 0)
        val rms = WavPcmToolkit.computeRms(testFrame)
        val redirectMethodAvailable = runCatching {
            android.media.AudioAttributes.Builder::class.java.getDeclaredMethod("setForCallRedirection")
            true
        }.getOrDefault(false)
        val elapsedMs = (System.nanoTime() - t0) / 1_000_000.0

        return mapOf(
            "preferred_strategy" to config.preferredAudioStrategy,
            "sample_rate_hz" to rate.toString(),
            "frame_bytes_20ms" to WavPcmToolkit.frameBytesForRate(rate).toString(),
            "call_redirect_api_ready" to redirectMethodAvailable.toString(),
            "synth_rms" to "%.4f".format(rms),
            "check_latency_ms" to "%.2f".format(elapsedMs)
        )
    }

    companion object {
        private const val TAG = "AdaptiveAudioEngine"
    }
}
