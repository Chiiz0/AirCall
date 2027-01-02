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

/** B can be unavailable on a particular ROM. Monitor its replacement without
 * repeatedly tearing down a live A/C route just because the far end is quiet. */
internal class RedirectRecovery {
    enum class Action { WAIT, SWITCH, FAIL }
    private var attempts = 0
    private var triedConnected = false

    fun decide(phase: CellularPhase, hardFailure: Boolean): Action {
        if (phase == CellularPhase.HELD || phase == CellularPhase.ENDED) return Action.WAIT
        if (attempts >= 2) return if (hardFailure && phase.canSend) Action.FAIL else Action.WAIT
        if (!hardFailure && (triedConnected || (!phase.canSend && attempts > 0))) return Action.WAIT
        attempts++
        if (phase.canSend) triedConnected = true
        return Action.SWITCH
    }
}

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
    private var probeOwner: Any? = null
    private var watchdogJob: Job? = null

    private val phase0Active = AtomicBoolean(false)
    @Volatile private var phase = CellularPhase.ENDED
    @Volatile private var incoming = false
    @Volatile private var routes = CallRouteHealth()
    val callPhase: String get() = phase.wire
    val isCellularConnected: Boolean get() = phase.canSend
    val routeSwitches: Int get() = routes.switches
    val routeSwitchMaxMs: Int get() = routes.maxMs
    internal val lastRouteDecision: RouteDecision? get() = routes.lastDecision
    private val totalFramesDelivered = AtomicLong(0L)
    private val health = DownlinkHealth()
    private val ringbackRoute = TelecomRingbackRoute(context)
    private val handset = HandsetMuteGuard(context, scope)
    private val session = HandsetSession()
    private var closed = false
    internal var onMediaFailure: ((String) -> Unit)? = null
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

    /** Observe the real modem track even when held. Never query or change routing here. */
    internal val diagnosticTxTrack: android.media.AudioTrack?
        get() = when (val tap = activeTap) {
            is CallRedirectAudioStrategy -> tap.diagnosticTxTrack
            is TelephonyDeviceAudioStrategy -> tap.diagnosticTxTrack
            else -> null
        }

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
        incoming = true
        phase = CellularPhase.RINGING
    }

    fun notifyCallHeld() {
        phase = CellularPhase.HELD
    }

    internal fun recoverIdleMute() = handset.recoverIdle()

    // No VOICE_DOWNLINK, uplink or WebRTC sender is started by these methods.
    // Standby setup closes the previous session, so arm only AFTER that point.
    @Synchronized
    internal fun prepareHandset(callId: String): Boolean {
        if (closed || phase0Active.get() || !session.begin(callId)) return false
        return !CallRoutePolicy.protectRedirect(DeviceProfile.model) || protectHandset()
    }

    @Synchronized
    fun prepareIncomingAnswer(callId: String): Boolean {
        if (!prepareHandset(callId)) return false
        if (CallRoutePolicy.retainSignallingRoute(DeviceProfile.model) && !ringbackRoute.start()) return false
        return recheckBeforeAnswer(callId)
    }

    @Synchronized
    fun recheckBeforeAnswer(callId: String): Boolean =
        !closed && session.owner == callId && !session.draining && handset.recheck()

    @Synchronized
    fun prepareOutgoingRingback(): Boolean =
        ringbackRoute.start() || !CallRoutePolicy.retainSignallingRoute(DeviceProfile.model)

    private fun protectHandset(): Boolean {
        val id = session.owner
        return handset.protect {
            if (id != null) onMediaFailure?.invoke(id)
        }
    }

    // Stop transport immediately on a remote hangup, keep the physical devices
    // muted until Telecom removes this specific call (or confirms it is gone).
    @Synchronized
    fun deferHandsetRelease(callId: String): Boolean = session.defer(callId)

    @Synchronized
    internal fun handsetOwner(): String? = session.owner

    @Synchronized
    internal fun waitingForRemoval(): String? = session.owner?.takeIf { session.draining }

    @Synchronized
    fun telecomRemoved(callId: String) {
        if (session.release(callId)) releaseHandset()
    }

    private fun releaseHandset() {
        try {
            ringbackRoute.stop()
        } finally {
            handset.stop()
        }
    }

    @Synchronized
    internal fun shutdown() {
        closed = true
        onMediaFailure = null
        try {
            stopCallBridge()
        } finally {
            waitingForRemoval()?.let(::telecomRemoved)
        }
    }

    @Synchronized
    fun notifyCallConnected(connected: Boolean): Boolean {
        if (closed || session.draining) return false
        val wasConnected = isCellularConnected
        if (connected) {
            // Recheck before publishing ACTIVE to either PCM worker, also on resume.
            if (!handset.recheck()) return false
            if (!wasConnected && activeTap == null && !handset.settleIncomingGain()) return false
            phase = CellularPhase.ACTIVE
            alertingSilentFrames.set(0)
            ringbackSampleCursor.set(0L)
            if (!wasConnected) {
                health.reset()
                connectedSignalFrames.set(0L)
            }
            (activeTap as? CallRedirectAudioStrategy)?.activateUplink()
            if (!CallRoutePolicy.retainSignallingRoute(DeviceProfile.model)) ringbackRoute.stop()
        } else if (phase != CellularPhase.RINGING) {
            phase = CellularPhase.DIALING
        }
        return true
    }

    @Synchronized
    fun startCallBridge(
        preferredRateHz: Int = config.sampleRateHz,
        forPhase0Probe: Boolean = false,
        onDownlinkPcm20ms: (ByteArray) -> Unit
    ): Boolean {
        if (closed || session.draining) return false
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
            // Physical isolation belongs to the call, not to a replaceable tap.
            // Other devices retain normal mode-5 gain unless using B or C.
            if (strategy.strategyName != GatewayConfig.STRATEGY_CALL_REDIRECT && !protectHandset()) return false
            if (strategy.start(preferredRateHz, wrappedCallback)) {
                activeTap = strategy
                if (!handset.recheck()) return false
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
        initial: CallRedirectAudioStrategy, preferredRateHz: Int, callback: (ByteArray) -> Unit,
        auto: Boolean, sessionRoutes: CallRouteHealth
    ) {
        watchdogJob?.cancel()
        val protectStartup = CallRoutePolicy.protectIncomingRx(DeviceProfile.model, auto, incoming, phase) &&
            initial.strategyName == GatewayConfig.STRATEGY_CALL_REDIRECT
        watchdogJob = scope.launch {
            var current = initial
            val recovery = RedirectRecovery()
            var lastCount = 0L
            var stalledPolls = 0
            while (isActive) {
                delay(500L)
                if (activeTap !== current || !current.isRunning) break

                val countNow = totalFramesDelivered.get()
                if (phase == CellularPhase.HELD) {
                    lastCount = countNow
                    stalledPolls = 0
                    continue
                }
                if (countNow == lastCount) {
                    stalledPolls++
                } else {
                    stalledPolls = 0
                    lastCount = countNow
                }

                val guarded = protectStartup && current === initial && isCellularConnected
                val missingRx = guarded && current.missingDownlink
                val readErrors = current.consecutiveReadErrors >= 25
                val readStalled = readErrors || stalledPolls >= 5 || missingRx
                val earlyDirect = DownlinkHealth.needsEarlyDirectRoute(
                    DeviceProfile.model, auto, phase == CellularPhase.RINGING,
                    alertingSilentFrames.get(), hasEarlyMedia.get()
                )
                val txFailed = isCellularConnected && current.uplinkFailed
                val routed = isCellularConnected && current.isRoutedToTelephony
                val silenced = if (guarded) current.clientSilenced else null
                val quiet = health.quietCount()
                fun record(action: RouteDecision.Action) {
                    sessionRoutes.lastDecision = RouteDecision(action, quiet, routed, silenced)
                }
                val action = when {
                    earlyDirect || txFailed || readStalled -> DownlinkHealth.Recovery.FALLBACK
                    guarded -> health.incomingRecovery(routed, silenced)
                    isCellularConnected -> health.recovery(
                        routed, preferDirect = auto && DeviceProfile.model.equals("PHB110", true)
                    )
                    else -> DownlinkHealth.Recovery.NONE
                }
                if (action == DownlinkHealth.Recovery.WAIT_FOR_SPEECH) {
                    if (sessionRoutes.lastDecision == null) record(RouteDecision.Action.WAIT_SPEECH)
                    continue
                }
                if (action == DownlinkHealth.Recovery.REOPEN_RX || action == DownlinkHealth.Recovery.DIRECT_RX) {
                    val direct = auto && action == DownlinkHealth.Recovery.DIRECT_RX
                    current.reopenDownlink(direct) {
                        if (activeTap !== current || routes !== sessionRoutes || !isCellularConnected) {
                            return@reopenDownlink false
                        }
                        if (guarded && !health.claimIncoming(action, current.isRoutedToTelephony, current.clientSilenced)) {
                            return@reopenDownlink false
                        }
                        record(if (direct) RouteDecision.Action.DIRECT_RX else RouteDecision.Action.REOPEN_RX)
                        Log.w(TAG, "No connected RX signal: $action (routed=$routed, quietFrames=$quiet)")
                        true
                    }
                    continue
                }
                if (auto && action == DownlinkHealth.Recovery.FALLBACK) {
                    val switched = synchronized(this@AdaptiveCallAudioEngine) {
                        if (activeTap !== current || routes !== sessionRoutes || session.draining || closed) return@launch
                        // A new signal or answer while we waited for the engine
                        // invalidates a decision made only from alerting silence.
                        if (earlyDirect && !readStalled &&
                            (phase != CellularPhase.RINGING || hasEarlyMedia.get())) return@synchronized false
                        val hardFailure = readStalled || (isCellularConnected && current.uplinkFailed)
                        if (guarded && !hardFailure) {
                            if (!isCellularConnected) return@synchronized false
                            // Mute verification can block on AudioService. Do it before
                            // committing a silence-only repair and consuming a retry.
                            if (!protectHandset()) {
                                session.owner?.let { onMediaFailure?.invoke(it) }
                                return@launch
                            }
                            if (!health.claimIncoming(action, current.isRoutedToTelephony, current.clientSilenced)) {
                                return@synchronized false
                            }
                        }
                        when (recovery.decide(phase, hardFailure)) {
                            RedirectRecovery.Action.WAIT -> return@synchronized false
                            RedirectRecovery.Action.FAIL -> {
                                Log.e(TAG, "Redirect audio still stalled after recovery")
                                session.owner?.let { onMediaFailure?.invoke(it) }
                                return@launch
                            }
                            RedirectRecovery.Action.SWITCH -> Unit
                        }
                        record(when {
                            missingRx -> RouteDecision.Action.RX_OPEN_FAILED
                            readErrors -> RouteDecision.Action.READ_ERRORS
                            readStalled -> RouteDecision.Action.READ_STALL
                            txFailed -> RouteDecision.Action.TX_FAILED
                            earlyDirect -> RouteDecision.Action.EARLY_DIRECT
                            else -> RouteDecision.Action.SILENT_FALLBACK
                        })
                        Log.w(TAG, "Redirect anomaly (readErrors=${current.consecutiveReadErrors}, stalledPolls=$stalledPolls, " +
                            "action=$action, alerting=$earlyDirect, routed=$routed, silenced=$silenced); probing Strategy B TYPE_TELEPHONY")
                        sessionRoutes.repair {
                            val fallbackB = TelephonyDeviceAudioStrategy(context, routes = sessionRoutes)
                            // Closing A releases mode 5 to Telecom. Protect both handset
                            // transducers BEFORE releasing it, including while B opens.
                            if ((!guarded || hardFailure) && !protectHandset()) {
                                session.owner?.let { onMediaFailure?.invoke(it) }
                                return@repair
                            }
                            current.stop()
                            val reengageA = CallRedirectAudioStrategy(
                                context, allowInCallModeCompat = false,
                                deferUplink = CallRoutePolicy.deferRedirectTx(DeviceProfile.model, auto, false, phase),
                                routes = sessionRoutes
                            )
                            val fallbackC = CallRedirectAudioStrategy(context, allowInCallModeCompat = true, routes = sessionRoutes)
                            when {
                                fallbackB.start(preferredRateHz, callback) -> {
                                    activeTap = fallbackB
                                    health.reset()
                                    Log.i(TAG, "Hot-swapped live call audio to Strategy B @ ${fallbackB.sampleRateHz}Hz")
                                }
                                // Keep the same handset protection even if B failed to open.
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
                                    session.owner?.let { onMediaFailure?.invoke(it) }
                                }
                            }
                        }
                        true
                    }
                    if (switched) {
                        // A/C replacements have fresh error counters and still
                        // need monitoring, including a deferred TX open at answer.
                        val next = activeTap as? CallRedirectAudioStrategy ?: break
                        if (next === current || routes !== sessionRoutes) break
                        current = next
                        lastCount = totalFramesDelivered.get()
                        stalledPolls = 0
                    }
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
        incoming = false
        val previous = routes
        val idle = CallRouteHealth()
        routes = idle
        phase0Active.set(false)
        probeOwner = null
        hasEarlyMedia.set(false)
        alertingSilentFrames.set(0)
        ringbackSampleCursor.set(0L)
        try {
            stopInternal(preservePhase0Flag = false)
        } finally {
            if (session.release()) releaseHandset()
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
    @Synchronized
    fun startPhase0WavProbe(
        wavOutPath: String = "/data/local/tmp/downlink.wav",
        wavInPath: String = "/data/local/tmp/test_tone.wav",
        durationSec: Int = 15,
        onComplete: ((Boolean, String) -> Unit)? = null
    ) {
        if (closed || session.owner != null || phase0Active.get() || phase != CellularPhase.ENDED) {
            onComplete?.invoke(false, "Another call or audio probe is active")
            return
        }
        val token = Any()
        probeOwner = token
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
                synchronized(this@AdaptiveCallAudioEngine) {
                    if (probeOwner === token) stopCallBridge()
                }
                val exportedPath = exportOutputWav(stagedOut, File(wavOutPath))
                val exported = exportedPath != null
                val summary = "strategy=$strat rate=${rate}Hz frames=${capturedFrames.get()} peakRms=${"%.4f".format(peakRms)} out=${exportedPath ?: wavOutPath} exported=$exported"
                Log.i(TAG, "Phase 0 WAV probe finished: $summary")
                onComplete?.invoke(exported, summary)
            }
        }
    }

    @Synchronized
    internal fun stopProbe() {
        if (probeOwner != null) stopCallBridge()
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
