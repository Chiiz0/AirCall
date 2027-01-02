package com.cellbridge.agent.audio

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioManager
import android.os.SystemClock
import android.util.Log
import androidx.annotation.Keep
import com.cellbridge.agent.config.GatewaySystemCommand
import com.cellbridge.agent.config.QuietGatewaySettings
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

/** A single owner survives A/B/C changes and Telecom's asynchronous disconnect. */
internal class HandsetSession {
    var owner: String? = null
        private set
    var draining = false
        private set

    fun begin(id: String): Boolean {
        if (id.isBlank() || draining || (owner != null && owner != id)) return false
        owner = id
        return true
    }

    fun defer(id: String): Boolean {
        if (id != owner) return false
        draining = true
        return true
    }

    fun release(removed: String? = null): Boolean {
        if (draining != (removed != null) || (removed != null && removed != owner)) return false
        owner = null
        draining = false
        return true
    }
}

internal interface HandsetControls {
    var voiceMuted: Boolean
    var micMuted: Boolean
    var receiverMuted: Boolean
}

/** ColorOS can report a muted STREAM_VOICE_CALL while AudioFlinger still has
 * nonzero voice gain. The voice HAL has a separate RX-device gate which it
 * re-applies when starting a voice session, independent of stream gain. */
@Keep
internal object OplusVoiceRx {
    const val QUERY = "OPLUS_GET_VC_DOWNLINK_MUTE_STATE"
    fun command(mute: Boolean) = "OPLUS_VC_DOWNLINK_MUTE_MODE=" + if (mute) "1" else "0"
    fun parse(reply: String): Boolean = when (reply.trim().removeSuffix(";")) {
        "$QUERY=enable" -> true
        "$QUERY=disable" -> false
        else -> error("Unknown voice RX gate state")
    }

    // ColorOS drops this parameter from normal app UIDs even with audio
    // routing privileges. Use the existing dedicated-gateway root grant only.
    @JvmStatic fun main(args: Array<String>) {
        require(android.os.Process.myUid() == 0 && args.size == 2)
        val target = args[0].toBooleanStrict()
        val deadline = args[1].toLong()
        val api = Class.forName("android.media.AudioSystem")
        val get = api.getMethod("getParameters", String::class.java)
        val set = api.getMethod("setParameters", String::class.java)
        fun read() = parse(get.invoke(null, QUERY) as String)
        if (read() != target) {
            require(deadline - SystemClock.elapsedRealtime() in 0L..1_500L)
            check(set.invoke(null, command(target)) == 0)
        }
        println("rx=" + read())
        System.out.flush()
    }
}

/** Snapshot only once. A Telecom unmute must not change what will be restored. */
internal class HandsetMute(
    private val controls: HandsetControls,
    private var pendingRestore: Int = 0,
    private val remember: (Int) -> Unit
) {
    private var restore: Int? = null

    fun enforce(): Boolean {
        val receiver = runCatching { controls.receiverMuted }.getOrNull() ?: return false
        val voice = runCatching { controls.voiceMuted }.getOrNull() ?: return false
        val mic = runCatching { controls.micMuted }.getOrNull() ?: return false
        if (restore == null) {
            val mask = pendingRestore or (if (voice) 0 else VOICE) or (if (mic) 0 else MIC) or
                (if (receiver) 0 else RECEIVER)
            if (mask != 0) remember(mask)
            restore = mask
        }
        if (!voice) runCatching { controls.voiceMuted = true }
        if (!mic) runCatching { controls.micMuted = true }
        if (!receiver) runCatching { controls.receiverMuted = true }
        // A successful binder call does not imply that the ROM honored the request.
        return runCatching {
            (receiver || controls.receiverMuted) && controls.voiceMuted && controls.micMuted
        }.getOrDefault(false)
    }

    fun release(): Boolean {
        val mask = restore ?: pendingRestore
        restore = null
        var pending = mask
        if (mask and VOICE != 0) runCatching {
            if (controls.voiceMuted) controls.voiceMuted = false
            if (!controls.voiceMuted) pending = pending and VOICE.inv()
        }
        if (mask and MIC != 0) runCatching {
            if (controls.micMuted) controls.micMuted = false
            if (!controls.micMuted) pending = pending and MIC.inv()
        }
        // Keep the receiver isolated until the framework has restored its gain.
        if (mask and RECEIVER != 0) runCatching {
            if (controls.receiverMuted) controls.receiverMuted = false
            if (!controls.receiverMuted) pending = pending and RECEIVER.inv()
        }
        pendingRestore = pending
        if (mask != 0) remember(pending)
        return pending == 0
    }

    private companion object {
        const val VOICE = 1
        const val MIC = 2
        const val RECEIVER = 4
    }
}

internal class HandsetMuteGuard(context: Context, private val scope: CoroutineScope) {
    private val app = context.applicationContext
    private val manager = app.getSystemService(AudioManager::class.java)
    private val quiet = QuietGatewaySettings(app)
    private var useReceiverGate = quiet.hasCallVibration
    private val saved = app.createDeviceProtectedStorageContext()
        .getSharedPreferences("handset_mute", Context.MODE_PRIVATE)
    private val state = HandsetMute(object : HandsetControls {
        override var receiverMuted: Boolean
            get() = !useReceiverGate || OplusVoiceRx.parse(manager.getParameters(OplusVoiceRx.QUERY))
            set(value) {
                if (!useReceiverGate) return
                val verified = GatewaySystemCommand.voiceRx(app, value) && receiverMuted == value
                Log.i(TAG, "Voice RX device mute=$value verified=$verified")
            }
        override var voiceMuted: Boolean
            get() = manager.isStreamMute(AudioManager.STREAM_VOICE_CALL)
            set(value) = manager.adjustStreamVolume(AudioManager.STREAM_VOICE_CALL,
                if (value) AudioManager.ADJUST_MUTE else AudioManager.ADJUST_UNMUTE, 0)
        override var micMuted: Boolean
            get() = manager.isMicrophoneMute
            set(value) { manager.isMicrophoneMute = value }
    }, saved.getInt(OWNED, 0)) { mask ->
        val edit = saved.edit()
        if (mask == 0) edit.remove(OWNED) else edit.putInt(OWNED, mask)
        if (!edit.commit()) Log.w(TAG, "Could not save handset mute ownership")
    }
    private var monitor: Job? = null
    private var wake: Channel<Unit>? = null
    private var receiver: BroadcastReceiver? = null
    private var modeListener: AudioManager.OnModeChangedListener? = null
    private var fastUntilMs = 0L

    @Synchronized fun recoverIdle() {
        if (monitor == null && saved.contains(OWNED)) {
            Log.i(TAG, "Restored interrupted handset protection=${state.release()}")
        }
    }

    @Synchronized fun protect(onFailure: () -> Unit): Boolean {
        if (monitor == null) {
            useReceiverGate = quiet.hasCallVibration && (quiet.enabled || saved.contains(OWNED))
            val signal = Channel<Unit>(Channel.CONFLATED)
            wake = signal
            if (useReceiverGate) {
                // ColorOS clears its RX state on MODE_NORMAL, including a
                // transient reset while moving between two bridge strategies.
                val onMode = AudioManager.OnModeChangedListener { signal.trySend(Unit) }
                runCatching {
                    manager.addOnModeChangedListener(app.mainExecutor, onMode)
                    modeListener = onMode
                }
            }
            val listener = object : BroadcastReceiver() {
                override fun onReceive(context: Context, intent: Intent) {
                    if (intent.action == AudioManager.ACTION_MICROPHONE_MUTE_CHANGED ||
                        intent.getIntExtra("android.media.EXTRA_VOLUME_STREAM_TYPE", -1) == AudioManager.STREAM_VOICE_CALL
                    ) signal.trySend(Unit)
                }
            }
            val filter = IntentFilter("android.media.VOLUME_CHANGED_ACTION").apply {
                addAction("android.media.STREAM_MUTE_CHANGED_ACTION")
                addAction(AudioManager.ACTION_MICROPHONE_MUTE_CHANGED)
            }
            runCatching {
                app.registerReceiver(listener, filter, Context.RECEIVER_NOT_EXPORTED)
                receiver = listener
            }.onFailure { Log.w(TAG, "Using periodic handset checks only", it) }
            // Keep checks independent of potentially blocking HAL setup. Never re-arm
            // a stopped guard from an old broadcast, delayed check or call failure.
            monitor = scope.launch {
                var failures = 0
                while (isActive) {
                    val interval = synchronized(this@HandsetMuteGuard) {
                        if (!isActive) return@launch
                        if (failures > 0 || SystemClock.elapsedRealtime() < fastUntilMs) 20L else 500L
                    }
                    // A long ringing/hold period can leave this worker in its slow
                    // interval. The answer and resume edges must interrupt that wait.
                    withTimeoutOrNull(interval) { signal.receive() }
                    val ok = synchronized(this@HandsetMuteGuard) {
                        if (!isActive) return@launch
                        state.enforce()
                    }
                    failures = if (ok) 0 else failures + 1
                    if (failures == 3) onFailure()
                }
            }
        }
        return recheck()
    }

    // Incoming calls reach STATE_ACTIVE before Telecom finishes restoring its
    // saved call gain. Let the mute reach AudioPolicy in MODE_IN_CALL, before
    // changing to mode 5. The independent RX gate is already closed throughout.
    // Never hold the monitor lock while waiting for a framework transition.
    fun settleIncomingGain(): Boolean {
        if (!useReceiverGate || monitor == null) return true
        val deadline = SystemClock.elapsedRealtime() + 450L
        var stable = 0
        do {
            if (manager.mode == AudioManager.MODE_IN_CALL && manager.isStreamMute(AudioManager.STREAM_VOICE_CALL)) {
                if (++stable >= 5) break
            } else stable = 0
            SystemClock.sleep(20)
        } while (SystemClock.elapsedRealtime() < deadline)
        return recheck()
    }

    @Synchronized fun recheck(): Boolean {
        if (monitor == null) return true
        fastUntilMs = SystemClock.elapsedRealtime() + 1_000L
        wake?.trySend(Unit)
        repeat(3) { attempt ->
            if (attempt != 0) SystemClock.sleep(15L)
            if (state.enforce()) return true
        }
        Log.e(TAG, "Cannot verify receiver, voice stream and microphone mute")
        return false
    }

    @Synchronized fun stop() {
        monitor?.cancel()
        monitor = null
        wake = null
        modeListener?.let { runCatching { manager.removeOnModeChangedListener(it) } }
        modeListener = null
        receiver?.let { runCatching { app.unregisterReceiver(it) } }
        receiver = null
        repeat(3) { attempt ->
            if (attempt != 0) SystemClock.sleep(15L)
            if (state.release()) return
        }
        Log.w(TAG, "Handset restore incomplete, retained pending ownership")
    }

    private companion object {
        const val TAG = "AirCallHandset"
        const val OWNED = "restore_unmuted"
    }
}
