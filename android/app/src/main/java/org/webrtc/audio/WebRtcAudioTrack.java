package org.webrtc.audio;

import android.content.Context;
import android.media.AudioAttributes;
import android.media.AudioManager;
import java.nio.ByteBuffer;

/**
 * AirCall playout endpoint for the stream-webrtc 1.3.10 Java ADM JNI ABI.
 * Pull NetEq at real-time cadence. The remote AudioTrackSink consumes PCM
 * inside nativeGetPlayoutData. Never open a second, muted hardware player.
 */
final class WebRtcAudioTrack {
    private final DigitalAudioClock clock = new DigitalAudioClock();
    private long handle;
    private ByteBuffer buffer;

    WebRtcAudioTrack(Context context, AudioManager manager) {}
    WebRtcAudioTrack(Context context, AudioManager manager, AudioAttributes attributes,
            JavaAudioDeviceModule.AudioTrackErrorCallback errors,
            JavaAudioDeviceModule.AudioTrackStateCallback state,
            boolean lowLatency, boolean volumeLogger) {}

    public void setNativeAudioTrack(long pointer) { handle = pointer; }

    private int initPlayout(int rate, int channels, double factor) {
        if (handle == 0 || rate != 48000 || channels != 1 || buffer != null) return -1;
        buffer = ByteBuffer.allocateDirect(DigitalAudioClock.BYTES);
        nativeCacheDirectBufferAddress(handle, buffer);
        return buffer.capacity();
    }

    private boolean startPlayout() {
        if (buffer == null || handle == 0) return false;
        return clock.start("AirCall-Decoder", now -> nativeGetPlayoutData(handle, buffer.capacity()));
    }

    private boolean stopPlayout() {
        clock.stop();
        buffer = null;
        return true;
    }

    private int getStreamMaxVolume() { return 1; }
    private boolean setStreamVolume(int volume) { return false; }
    private int getStreamVolume() { return 1; }
    private int GetPlayoutUnderrunCount() { return 0; }
    private int getBufferSizeInFrames() { return DigitalAudioClock.SAMPLES; }
    private int getInitialBufferSizeInFrames() { return DigitalAudioClock.SAMPLES; }
    public void setSpeakerMute(boolean muted) {} // No hardware output.
    private static native void nativeCacheDirectBufferAddress(long pointer, ByteBuffer buffer);
    private static native void nativeGetPlayoutData(long pointer, int bytes);
}
