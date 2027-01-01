package com.cellbridge.agent.audio

import android.media.AudioRecord
import android.media.AudioTrack
import android.util.Log

// A route change can invalidate the native handle before stop/pause. Always
// release the Java owner as well, including during rejected rate negotiations.
internal fun AudioRecord?.stopAndRelease() {
    val record = this ?: return
    runCatching { if (record.recordingState == AudioRecord.RECORDSTATE_RECORDING) record.stop() }
    runCatching { record.release() }.onFailure { Log.w("CallAudioTap", "RX release failed", it) }
}

internal fun AudioTrack?.stopAndRelease() {
    val track = this ?: return
    runCatching { track.pause() }
    runCatching { track.flush() }
    runCatching { track.stop() }
    runCatching { track.release() }.onFailure { Log.w("CallAudioTap", "TX release failed", it) }
}
