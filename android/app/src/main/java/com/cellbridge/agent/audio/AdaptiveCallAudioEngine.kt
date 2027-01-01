package com.cellbridge.agent.audio

import android.app.AppOpsManager
import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioManager
import android.os.Process
import android.util.Log
import com.cellbridge.agent.CellBridgeApplication
import com.cellbridge.agent.config.GatewayConfig
import com.cellbridge.agent.hardware.DeviceProfile
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import java.io.File
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

/**
 * Adaptive SM8550 digital call audio orchestrator:
 * - Prefers Strategy A (Android 13+ MODE_CALL_REDIRECT)
 * - Automatically monitors live frame delivery & RMS energy, hot-swapping to Strategy B
 *   (AudioDeviceInfo.TYPE_TELEPHONY) if firmware stalls or outputs continuous digital zero-energy
 * - Supports SELinux-safe Phase 0 WAV capture/injection and Phase 3 health diagnostics.
 */
class AdaptiveCallAudioEngine(private val context: Context) {

    private val config = GatewayConfig(context)
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    @Volatile
    private var activeTap: CallAudioTap? = null

    private var probeJob: Job? = null
    private var watchdogJob: Job? = null

    private val phase0Active = AtomicBoolean(false)
    @Volatile private var phase = CellularPhase.ENDED
    @Volatile private var routes = CallRouteHealth()
    val callPhase: String get() = phase.wire
    val isCellularConnected: Boolean get() = phase.canSend
    val routeSwitches: Int get() = routes.switches
    val routeSwitchMaxMs: Int get() = routes.maxMs
    private val totalFramesDelivered = AtomicLong(0L)
    private val health = DownlinkHealth()
    private val ringbackRoute = TelecomRingbackRoute(context)
    private val connectedSignalFrames = AtomicLong(0L)
    private val hasEarlyMedia = AtomicBoolean(false)
    private val alertingSilentFrames = AtomicInteger(0)
    private val ringbackSampleCursor = AtomicLong(0L)

    val isPhase0ProbeRunning: Boolean
        get() = phase0Active.get()

    val activeStrategyName: String
        get() = activeTap?.strategyName ?: config.preferredAudioStrategy

    val activeSampleRateHz: Int
        get() = activeTap?.sampleRateHz ?: config.sampleRateHz

    // Pair each queued TX frame with the tap that determined its sample rate.
    internal val uplinkTap: CallAudioTap?
        get() = activeTap?.takeIf { isCellularConnected && it.isUplinkReady }

    val isCallAudioActive: Boolean
        get() = synchronized(this) { activeTap?.isRunning == true }

    fun notifyCallAlerting(alerting: Boolean) {
        if (alerting) phase = CellularPhase.RINGING
        else if (!isCellularConnected && phase != CellularPhase.HELD) phase = CellularPhase.DIALING
        if (!alerting) {
            hasEarlyMedia.set(false)
            alertingSilentFrames.set(0)
            ringbackSampleCursor.set(0L)
        }
    }

    fun notifyIncomingRinging() {
        phase = CellularPhase.RINGING
    }

    fun notifyCallHeld() {
        phase = CellularPhase.HELD
    }

    fun prepareOutgoingRingback() {
        ringbackRoute.start()
    }

    @Synchronized
    fun notifyCallConnected(connected: Boolean) {
        val wasConnected = isCellularConnected
        if (connected) {
            phase = CellularPhase.ACTIVE
            alertingSilentFrames.set(0)
            ringbackSampleCursor.set(0L)
            if (!wasConnected) {
                health.reset()
                connectedSignalFrames.set(0L)
            }
            // Telecom restores the call volume asynchronously on ACTIVE. Start
            // protection before the blocking AudioPolicy teardown, not after it.
            (activeTap as? TelephonyDeviceAudioStrategy)?.let { tap ->
                tap.protectHandset()
                if (!wasConnected) {
                    scope.launch {
                        repeat(30) {
                            delay(20L)
                            if (activeTap !== tap || !isCellularConnected) return@launch
                            tap.recheckHandsetMute()
                        }
                    }
                }
            }
            (activeTap as? CallRedirectAudioStrategy)?.activateUplink()
            if (!CallRoutePolicy.retainSignallingRoute(DeviceProfile.model)) ringbackRoute.stop()
        } else if (phase != CellularPhase.RINGING) {
            phase = CellularPhase.DIALING
        }
    }

    @Synchronized
    fun startCallBridge(
        preferredRateHz: Int = config.sampleRateHz,
        forPhase0Probe: Boolean = false,
        onDownlinkPcm20ms: (ByteArray) -> Unit
    ): Boolean {
        if (!forPhase0Probe && phase0Active.get()) {
            Log.i(TAG, "Skipping WebRTC startCallBridge while Phase 0 WAV probe owns CallAudioTap")
            return true
        }
        stopInternal(preservePhase0Flag = forPhase0Probe)

        val preference = config.preferredAudioStrategy
        val sessionRoutes = CallRouteHealth()
        routes = sessionRoutes
        val auto = preference == GatewayConfig.STRATEGY_AUTO
        val deferTx = CallRoutePolicy.deferRedirectTx(DeviceProfile.model, auto, forPhase0Probe, phase)
        fun redirect(compat: Boolean) = CallRedirectAudioStrategy(
            context, compat, allowMixedProbe = forPhase0Probe,
            deferUplink = deferTx && !compat, routes = sessionRoutes
        )
        fun direct() = TelephonyDeviceAudioStrategy(context, allowMixedProbe = forPhase0Probe, routes = sessionRoutes)
        val candidates: List<CallAudioTap> = when (preference) {
            GatewayConfig.STRATEGY_CALL_REDIRECT -> listOf(redirect(compat = false))
            GatewayConfig.STRATEGY_TELEPHONY_DEVICE -> listOf(direct())
            GatewayConfig.STRATEGY_INCALL_REDIRECT_COMPAT -> listOf(redirect(compat = true))
            else -> listOf(
                redirect(compat = false),
                direct(),
                redirect(compat = true)
            )
        }

        totalFramesDelivered.set(0L)
        hasEarlyMedia.set(false)
        health.reset()
        connectedSignalFrames.set(0L)
        alertingSilentFrames.set(0)
        ringbackSampleCursor.set(0L)

        val wrappedCallback: (ByteArray) -> Unit = frameReceived@{ frame ->
            if (routes !== sessionRoutes) return@frameReceived
            totalFramesDelivered.incrementAndGet()
            val rms = WavPcmToolkit.computeRms(frame)
            if (isCellularConnected) {
                health.observe(rms)
                if (rms >= 0.00045) {
                    val count = connectedSignalFrames.incrementAndGet()
                    if (count == 1L || count % 250L == 0L) {
                        Log.i(TAG, "Connected raw RX signal frames=$count source=${activeTap?.downlinkSource}")
                    }
                }
                onDownlinkPcm20ms(frame)
            } else if (phase == CellularPhase.HELD) {
                // The digital ADM provides its own clock while no call is active.
                return@frameReceived
            } else if (!forPhase0Probe && phase == CellularPhase.RINGING) {
                // Outgoing SIP 180 Ringing: if carrier sends real early media (CRBT / voice prompt), stream it directly;
                // if carrier uses out-of-band alerting (pure digital silence on Telephony Rx while Telecom's local
                // RingbackPlayer is muted on OnePlus 11), synthesize a smooth 450Hz comfort ringback tone (1s ON / 4s OFF)
                // so the user hears native waiting ringback exclusively on iOS!
                if (rms < 0.00045) {
                    val silentCnt = alertingSilentFrames.incrementAndGet()
                    if (silentCnt >= 20) { // >= 400ms without carrier early media
                        // A replacement tap can deliver frames before it is published.
                        val rate = frame.size / 2 * (1000 / WavPcmToolkit.FRAME_DURATION_MS)
                        onDownlinkPcm20ms(synthesizeComfortRingback20ms(rate))
                    } else {
                        onDownlinkPcm20ms(frame)
                    }
                } else {
                    hasEarlyMedia.set(true)
                    alertingSilentFrames.set(0)
                    ringbackSampleCursor.set(0L)
                    onDownlinkPcm20ms(frame)
                }
            } else {
                onDownlinkPcm20ms(frame)
            }
        }

        for (strategy in candidates) {
            if (strategy.start(preferredRateHz, wrappedCallback)) {
                activeTap = strategy
                Log.i(TAG, "CallAudioTap active using ${strategy.strategyName} @ ${strategy.sampleRateHz}Hz")
                if (strategy is CallRedirectAudioStrategy && !forPhase0Probe) {
                    startLiveFallbackWatchdog(strategy, preferredRateHz, wrappedCallback, auto, sessionRoutes)
                }
                return true
            }
        }
        Log.e(TAG, "All digital CallAudioTap strategies failed to initialize")
        return false
    }

    private fun startLiveFallbackWatchdog(
        current: CallRedirectAudioStrategy, preferredRateHz: Int, callback: (ByteArray) -> Unit,
        auto: Boolean, sessionRoutes: CallRouteHealth
    ) {
        watchdogJob?.cancel()
        watchdogJob = scope.launch {
            var lastCount = 0L
            var stalledPolls = 0
            while (isActive) {
                delay(500L)
                if (activeTap !== current || !current.isRunning) break

                val countNow = totalFramesDelivered.get()
                if (countNow == lastCount) {
                    stalledPolls++
                } else {
                    stalledPolls = 0
                    lastCount = countNow
                }

                val readStalled = current.consecutiveReadErrors >= 25 || stalledPolls >= 5 // >= 2.5s zero reads
                val earlyDirect = DownlinkHealth.needsEarlyDirectRoute(
                    DeviceProfile.model, auto, phase == CellularPhase.RINGING,
                    alertingSilentFrames.get(), hasEarlyMedia.get()
                )
                val action = when {
                    earlyDirect || (isCellularConnected && current.uplinkFailed) -> DownlinkHealth.Recovery.FALLBACK
                    isCellularConnected && !readStalled -> health.recovery(
                        current.isRoutedToTelephony, preferDirect = auto && DeviceProfile.model.equals("PHB110", true)
                    )
                    else -> DownlinkHealth.Recovery.NONE
                }
                if (action == DownlinkHealth.Recovery.REOPEN_RX || action == DownlinkHealth.Recovery.DIRECT_RX) {
                    Log.w(TAG, "No connected RX signal: $action (${current.routedSummary})")
                    current.reopenDownlink(direct = auto && action == DownlinkHealth.Recovery.DIRECT_RX)
                    continue
                }
                if (auto && (readStalled || action == DownlinkHealth.Recovery.FALLBACK)) {
                    Log.w(
                        TAG,
                        "Strategy A live anomaly (readErrors=${current.consecutiveReadErrors}, stalledPolls=$stalledPolls, " +
                            "action=$action, alerting=$earlyDirect, route=${current.routedSummary}); probing Strategy B TYPE_TELEPHONY"
                    )
                    val switched = synchronized(this@AdaptiveCallAudioEngine) {
                        if (activeTap !== current) return@launch
                        // A new signal or answer while we waited for the engine
                        // invalidates a decision made only from alerting silence.
                        if (earlyDirect && !readStalled &&
                            (phase != CellularPhase.RINGING || hasEarlyMedia.get())) return@synchronized false
                        sessionRoutes.repair {
                            val fallbackB = TelephonyDeviceAudioStrategy(context, routes = sessionRoutes)
                            // Closing A releases mode 5 to Telecom. Protect both handset
                            // transducers BEFORE releasing it, including while B opens.
                            fallbackB.protectHandset()
                            current.stop()
                            val reengageA = CallRedirectAudioStrategy(context, allowInCallModeCompat = false, routes = sessionRoutes)
                            val fallbackC = CallRedirectAudioStrategy(context, allowInCallModeCompat = true, routes = sessionRoutes)
                            when {
                                fallbackB.start(preferredRateHz, callback) -> {
                                    activeTap = fallbackB
                                    health.reset()
                                    Log.i(TAG, "Hot-swapped live call audio to Strategy B @ ${fallbackB.sampleRateHz}Hz")
                                }
                                // Prefer re-engaging clean MODE_CALL_REDIRECT (which disconnects physical earpiece!)
                                // before falling back to MODE_IN_CALL compat where STREAM_VOICE_CALL cannot mute to 0.
                                reengageA.start(preferredRateHz, callback) -> {
                                    activeTap = reengageA
                                    health.reset()
                                    Log.i(TAG, "Re-engaged Strategy A MODE_CALL_REDIRECT (${reengageA.routedSummary})")
                                }
                                fallbackC.start(preferredRateHz, callback) -> {
                                    activeTap = fallbackC
                                    health.reset()
                                    Log.i(TAG, "Hot-swapped live call audio to Strategy C @ ${fallbackC.sampleRateHz}Hz")
                                }
                                else -> {
                                    Log.e(TAG, "All digital call audio recovery attempts failed")
                                }
                            }
                        }
                        true
                    }
                    if (switched) break
                }
            }
        }
    }

    fun writeUplinkFrame(pcm20ms: ByteArray): Boolean {
        return activeTap?.writeUplinkFrame(pcm20ms) ?: false
    }

    @Synchronized
    fun stopCallBridge() {
        phase = CellularPhase.ENDED
        val previous = routes
        val idle = CallRouteHealth()
        routes = idle
        phase0Active.set(false)
        hasEarlyMedia.set(false)
        alertingSilentFrames.set(0)
        ringbackSampleCursor.set(0L)
        try {
            stopInternal(preservePhase0Flag = false)
        } finally {
            ringbackRoute.stop()
            if (previous.hasInputs()) scope.launch {
                delay(500L) // allow audioserver to publish the stopped state
                if (routes === idle && phase == CellularPhase.ENDED) auditCaptureRelease(previous, idle)
            }
        }
    }

    // AppOps accounting may lag actual AudioRecord shutdown on vendor ROMs.
    // Check only our UID and our own session IDs. This never changes AppOps,
    // recording permissions, system microphone indicators or other recordings.
    private fun auditCaptureRelease(previous: CallRouteHealth, idle: CallRouteHealth) {
        val ops = context.getSystemService(AppOpsManager::class.java)
        fun active(name: String): Boolean? = runCatching {
            ops.isOpActive(name, Process.myUid(), context.packageName)
        }.getOrNull()
        val open = runCatching {
            context.getSystemService(AudioManager::class.java).activeRecordingConfigurations
                .count { previous.ownsInput(it.clientAudioSessionId) }
        }.getOrNull()
        val mic = active(AppOpsManager.OPSTR_RECORD_AUDIO)
        val phone = active("android:record_incoming_phone_audio") // absent on older releases
        if (routes !== idle || phase != CellularPhase.ENDED) return
        Log.i(TAG, "Capture teardown: activeInputs=$open micOp=$mic phoneDownlinkOp=$phone " +
            "routeRepairs=${previous.switches} maxRepairMs=${previous.maxMs}")
    }

    /**
     * Generates one click-free 20ms mono PCM16 comfort ringback frame (450Hz, 1.0s ON / 4.0s OFF cadence,
     * with 12ms raised-cosine envelope edges) for out-of-band VoLTE SIP 180 Ringing.
     */
    private fun synthesizeComfortRingback20ms(sampleRateHz: Int): ByteArray {
        val frameBytes = WavPcmToolkit.frameBytesForRate(sampleRateHz)
        val samplesPerFrame = frameBytes / 2
        val cycleSamples = sampleRateHz * 5L // 5.0s full cycle
        val onSamples = sampleRateHz * 1L    // 1.0s tone ON, 4.0s silence
        val fadeSamples = (sampleRateHz * 12) / 1000 // 12ms smooth fade in/out
        val startCursor = ringbackSampleCursor.getAndAdd(samplesPerFrame.toLong())

        val out = ByteArray(frameBytes)
        var byteIdx = 0
        val twoPiF = 2.0 * Math.PI * 450.0 / sampleRateHz.toDouble()
        for (i in 0 until samplesPerFrame) {
            val posInCycle = (startCursor + i) % cycleSamples
            val sampleShort: Short = if (posInCycle < onSamples) {
                val env = when {
                    posInCycle < fadeSamples ->
                        0.5 * (1.0 - kotlin.math.cos(Math.PI * posInCycle.toDouble() / fadeSamples))
                    posInCycle > onSamples - fadeSamples ->
                        0.5 * (1.0 - kotlin.math.cos(Math.PI * (onSamples - posInCycle).toDouble() / fadeSamples))
                    else -> 1.0
                }
                val v = kotlin.math.sin(twoPiF * (startCursor + i).toDouble()) * 0.10 * env * 32767.0
                v.toInt().coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt()).toShort()
            } else {
                0
            }
            val iv = sampleShort.toInt()
            out[byteIdx] = (iv and 0xFF).toByte()
            out[byteIdx + 1] = ((iv ushr 8) and 0xFF).toByte()
            byteIdx += 2
        }
        return out
    }

    private fun stopInternal(preservePhase0Flag: Boolean) {
        if (!preservePhase0Flag) {
            phase0Active.set(false)
        }
        watchdogJob?.cancel()
        watchdogJob = null
        probeJob?.cancel()
        probeJob = null
        val previous = activeTap
        activeTap = null
        previous?.stop()
    }

    /**
     * Phase 0 ADB Verification Probe:
     * Captures cellular downlink to [wavOutPath] while injecting [wavInPath] (or synthesized 440Hz tone)
     * into the cellular uplink for [durationSec] seconds. Stages via app cacheDir + root `cp` when
     * targeting `/data/local/tmp` under Enforcing SELinux.
     */
    fun startPhase0WavProbe(
        wavOutPath: String = "/data/local/tmp/downlink.wav",
        wavInPath: String = "/data/local/tmp/test_tone.wav",
        durationSec: Int = 15,
        onComplete: ((Boolean, String) -> Unit)? = null
    ) {
        phase0Active.set(true)
        phase = CellularPhase.ACTIVE
        val stagedOut = File(context.cacheDir, "phase0_downlink.wav")
        val capturedFrames = AtomicLong(0)
        var peakRms = 0.0
        var writerRef: WavPcmToolkit.StreamingWavWriter? = null

        val started = startCallBridge(config.sampleRateHz, forPhase0Probe = true) { frame ->
            writerRef?.writePcm(frame)
            capturedFrames.incrementAndGet()
            val rms = WavPcmToolkit.computeRms(frame)
            if (rms > peakRms) peakRms = rms
        }

        if (!started) {
            stopCallBridge()
            onComplete?.invoke(false, "failed to start CallAudioTap")
            return
        }

        val rate = activeSampleRateHz
        val writer = runCatching {
            WavPcmToolkit.StreamingWavWriter(stagedOut, rate)
        }.getOrElse { err ->
            Log.e(TAG, "Cannot open staged WAV output: ${err.message}")
            stopCallBridge()
            onComplete?.invoke(false, "open wav error: ${err.message}")
            return
        }
        writerRef = writer

        val readableInFile = stageReadableInputWav(File(wavInPath))
        val preloadedFrames = if (readableInFile != null) {
            WavPcmToolkit.readWavFrames(readableInFile, rate)
        } else {
            emptyList()
        }

        probeJob = scope.launch {
            var idx = 0L
            val durationMs = durationSec.coerceIn(1, 120) * 1000L
            val endMs = System.currentTimeMillis() + durationMs
            var nextFrameNs = System.nanoTime()
            val frameStepNs = WavPcmToolkit.FRAME_DURATION_MS * 1_000_000L
            try {
                while (isActive && System.currentTimeMillis() < endMs && isCallAudioActive) {
                    val txFrame = if (preloadedFrames.isNotEmpty()) {
                        preloadedFrames[(idx % preloadedFrames.size).toInt()]
                    } else {
                        WavPcmToolkit.generateSineFrame(rate, 440.0, idx)
                    }
                    writeUplinkFrame(txFrame)
                    idx++
                    nextFrameNs += frameStepNs
                    val sleepMs = (nextFrameNs - System.nanoTime()) / 1_000_000L
                    if (sleepMs > 1L) {
                        delay(sleepMs)
                    }
                }
            } finally {
                writerRef = null
                runCatching { writer.close() }
                val strat = activeStrategyName
                stopCallBridge()
                val exportedPath = exportOutputWav(stagedOut, File(wavOutPath))
                val exported = exportedPath != null
                val summary = "strategy=$strat rate=${rate}Hz frames=${capturedFrames.get()} peakRms=${"%.4f".format(peakRms)} out=${exportedPath ?: wavOutPath} exported=$exported"
                Log.i(TAG, "Phase 0 WAV probe finished: $summary")
                onComplete?.invoke(exported, summary)
            }
        }
    }

    private fun stageReadableInputWav(inFile: File): File? {
        if (inFile.exists() && inFile.canRead()) return inFile
        val extFallback = context.externalCacheDir?.let { File(it, inFile.name) }
        if (extFallback != null && extFallback.exists() && extFallback.canRead() && extFallback.length() > 44L) {
            return extFallback
        }
        val staged = File(context.cacheDir, "phase0_input_tone.wav")
        runCatching { if (staged.exists()) staged.delete() }
        val qIn = shellQuote(inFile.absolutePath)
        val qStaged = shellQuote(staged.absolutePath)
        val copied = execRootShell("if [ -f $qIn ]; then cp $qIn $qStaged && chmod 0644 $qStaged; fi")
        return if (copied && staged.exists() && staged.length() > 44L) staged else null
    }

    private fun exportOutputWav(stagedOut: File, targetOut: File): String? {
        if (!stagedOut.exists()) return null
        val extMirror = runCatching {
            context.externalCacheDir?.let { dir ->
                dir.mkdirs()
                val f = File(dir, targetOut.name)
                stagedOut.copyTo(f, overwrite = true)
                f
            }
        }.getOrNull()

        val directOk = runCatching {
            targetOut.parentFile?.mkdirs()
            stagedOut.copyTo(targetOut, overwrite = true)
            true
        }.getOrDefault(false)
        if (directOk) return targetOut.absolutePath

        val qStaged = shellQuote(stagedOut.absolutePath)
        val qTarget = shellQuote(targetOut.absolutePath)
        if (execRootShell("cp $qStaged $qTarget && chmod 0666 $qTarget")) {
            return targetOut.absolutePath
        }
        return extMirror?.takeIf { it.exists() }?.absolutePath
    }

    private fun execRootShell(cmd: String): Boolean {
        return runCatching {
            val proc = ProcessBuilder("su", "-c", cmd).redirectErrorStream(true).start()
            proc.waitFor(10, TimeUnit.SECONDS) && proc.exitValue() == 0
        }.getOrDefault(false)
    }

    /**
     * Phase 3 remote diagnostic self-test invoked from iOS OnePlus 11 Monitor panel.
     */
    fun runDiagnosticSelfTest(): Map<String, String> {
        val t0 = System.nanoTime()
        CellBridgeApplication.unlockHiddenApis()
        val rate = config.sampleRateHz
        val testFrame = WavPcmToolkit.generateSineFrame(rate, 880.0, 0)
        val downsampled = WavPcmToolkit.resamplePcm16Mono(testFrame, 48000, 16000)
        val upsampled = WavPcmToolkit.resamplePcm16Mono(downsampled, 16000, 48000)
        val rms = WavPcmToolkit.computeRms(upsampled)
        val redirectMethodAvailable = runCatching {
            android.media.AudioAttributes.Builder::class.java.getDeclaredMethod("setForCallRedirection")
            true
        }.getOrDefault(false)
        val interceptPermGranted = context.checkSelfPermission("android.permission.CALL_AUDIO_INTERCEPTION") ==
            PackageManager.PERMISSION_GRANTED
        val elapsedMs = (System.nanoTime() - t0) / 1_000_000.0

        return mapOf(
            "device" to DeviceProfile.displayModelLabel(),
            "soc" to DeviceProfile.socModel.ifBlank { "unknown" },
            "rom" to DeviceProfile.romFamily,
            "preferred_strategy" to config.preferredAudioStrategy,
            "active_strategy" to activeStrategyName,
            "route_summary" to ((activeTap as? CallRedirectAudioStrategy)?.routedSummary ?: "n/a"),
            "total_dl_frames" to totalFramesDelivered.get().toString(),
            "sample_rate_hz" to rate.toString(),
            "frame_bytes_20ms" to WavPcmToolkit.frameBytesForRate(rate).toString(),
            "hidden_api_unlocked" to CellBridgeApplication.hiddenApiUnlocked.toString(),
            "call_redirect_api_ready" to redirectMethodAvailable.toString(),
            "call_intercept_perm" to interceptPermGranted.toString(),
            "resample_loopback_rms" to "%.4f".format(rms),
            "check_latency_ms" to "%.2f".format(elapsedMs)
        )
    }

    companion object {
        private const val TAG = "AdaptiveAudioEngine"
        private fun shellQuote(raw: String): String = "'" + raw.replace("'", "'\"'\"'") + "'"
    }
}
