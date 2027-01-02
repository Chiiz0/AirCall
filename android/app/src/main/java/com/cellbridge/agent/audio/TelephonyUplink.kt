package com.cellbridge.agent.audio

import android.media.AudioDeviceInfo
import android.media.AudioRouting
import android.media.AudioTrack
import android.os.Build
import android.os.SystemClock

// getRoutedDevice() reports only the first output on Android 16. Reject a
// simultaneous handset route even if the first reported device is the modem.
// Resolve the newer API once because this project also builds with SDK 34.
private val routedDevicesMethod by lazy {
    runCatching {
        AudioTrack::class.java.getMethod("getRoutedDevices")
    }.getOrNull()
}

internal inline fun <T> onlyTelephonyOutputs(devices: List<T>?, isModem: (T) -> Boolean): Boolean =
    !devices.isNullOrEmpty() && devices.all(isModem)

internal fun AudioTrack.isTelephonyTx(): Boolean = runCatching {
    if (playState != AudioTrack.PLAYSTATE_PLAYING) return false
    if (Build.VERSION.SDK_INT < 36) {
        routedDevice?.let { it.isSink && it.type == AudioDeviceInfo.TYPE_TELEPHONY } == true
    } else {
        onlyTelephonyOutputs(routedDevicesMethod?.invoke(this) as? List<*>) {
            it is AudioDeviceInfo && it.isSink && it.type == AudioDeviceInfo.TYPE_TELEPHONY
        }
    }
}.getOrDefault(false)

private fun AudioTrack.discardTx() {
    // A blocking write can be in flight. Never resume this track or replay its
    // queued speech after the route comes back. Recovery creates a new track.
    runCatching { pause() }
    runCatching { flush() }
}

// Stateless listener owned by the track. It never retains a call or restarts
// playback. A reroute while the writer is blocked must also interrupt playout.
private val routeListener = AudioRouting.OnRoutingChangedListener { sender ->
    val track = sender as? AudioTrack
    if (track != null && track.playState == AudioTrack.PLAYSTATE_PLAYING && !track.isTelephonyTx()) {
        track.discardTx()
    }
}

internal fun AudioTrack.startTelephonyTx(): Boolean = runCatching {
    play()
    addOnRoutingChangedListener(routeListener, null)
    isTelephonyTx()
}.getOrDefault(false)

/** Single writer on the cellular TX worker. Route queries do not run in NetEq. */
internal class TelephonyTxGuard(private val nowMs: () -> Long = SystemClock::elapsedRealtime) {
    private var nextRepairMs = 0L
    private var retired: Any? = null

    fun write(
        track: AudioTrack, pcm: ByteArray, current: () -> Boolean, repair: () -> Unit
    ): Boolean = writeIfRouted(
        track, current, track::isTelephonyTx, track::discardTx, repair
    ) {
        track.write(pcm, 0, pcm.size, AudioTrack.WRITE_BLOCKING) == pcm.size
    }

    internal fun writeIfRouted(
        track: Any,
        current: () -> Boolean,
        routed: () -> Boolean,
        discard: () -> Unit,
        repair: () -> Unit,
        submit: () -> Boolean
    ): Boolean {
        if (!current()) return false
        if (retired !== track) {
            val safe = runCatching { routed() }.getOrDefault(false)
            // A stop or rebind may have overtaken the native route query.
            if (!current()) return false
            if (safe && runCatching { submit() }.getOrDefault(false)) return true
            if (!current()) return false
            retired = track
            discard()
        }
        val now = nowMs()
        if (now >= nextRepairMs) {
            nextRepairMs = now + 500L
            repair()
        }
        // A recovered track receives fresh frames only.
        return false
    }
}
