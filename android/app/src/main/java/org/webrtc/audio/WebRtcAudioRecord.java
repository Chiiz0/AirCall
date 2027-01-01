package org.webrtc.audio;

import android.content.Context;
import android.media.AudioDeviceInfo;
import android.media.AudioManager;
import java.nio.ByteBuffer;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;

/**
 * AirCall digital input for the Java ADM JNI ABI of stream-webrtc 1.3.10.
 * No Android microphone, permission probe or fallback input. Only the registered
 * call tap can supply samples. Standby and capture gaps produce digital silence.
 */
public final class WebRtcAudioRecord {
    public interface Source { void read10ms(ByteBuffer destination, long nowNs); }
    private final DigitalAudioClock clock = new DigitalAudioClock();
    private final byte[] silence = new byte[DigitalAudioClock.BYTES];
    private volatile Source source;
    private long handle;
    private ByteBuffer buffer;

    WebRtcAudioRecord(Context context, AudioManager manager) {}
    public WebRtcAudioRecord(Context context, ScheduledExecutorService executor, AudioManager manager,
            int source, int format, JavaAudioDeviceModule.AudioRecordErrorCallback errors,
            JavaAudioDeviceModule.AudioRecordStateCallback state,
            JavaAudioDeviceModule.SamplesReadyCallback samples, boolean aec, boolean ns) {}

    public static void bind(JavaAudioDeviceModule adm, Source source) {
        adm.audioInput.source = source;
    }

    static ScheduledExecutorService newDefaultScheduler() {
        // Required by JavaAudioDeviceModule.Builder. No hardware polling tasks are scheduled.
        return Executors.newSingleThreadScheduledExecutor();
    }

    public void setNativeAudioRecord(long pointer) { handle = pointer; }
    boolean isAcousticEchoCancelerSupported() { return false; }
    boolean isNoiseSuppressorSupported() { return false; }
    boolean isAudioConfigVerified() { return false; }
    boolean isAudioSourceMatchingRecordingSession() { return false; }
    private boolean enableBuiltInAEC(boolean enabled) { return !enabled; }
    private boolean enableBuiltInNS(boolean enabled) { return !enabled; }
    public boolean setNoiseSuppressorEnabled(boolean enabled) { return !enabled; }
    void setPreferredDevice(AudioDeviceInfo device) {}
    public void setMicrophoneMute(boolean muted) {} // No hardware endpoint. Digital mute is on the sender.

    private int initRecording(int rate, int channels) {
        if (handle == 0 || rate != 48000 || channels != 1 || buffer != null) return -1;
        buffer = ByteBuffer.allocateDirect(DigitalAudioClock.BYTES);
        nativeCacheDirectBufferAddress(handle, buffer);
        return DigitalAudioClock.SAMPLES;
    }

    private boolean startRecording() {
        if (buffer == null || handle == 0) return false;
        return clock.start("AirCall-Encoder", now -> {
            buffer.clear();
            Source tap = source;
            if (tap != null) tap.read10ms(buffer, now);
            if (buffer.position() != silence.length) {
                buffer.clear();
                buffer.put(silence);
            }
            nativeDataIsRecorded(handle, silence.length, now);
        });
    }

    private boolean stopRecording() {
        clock.stop();
        buffer = null;
        return true;
    }

    private native void nativeCacheDirectBufferAddress(long pointer, ByteBuffer buffer);
    private native void nativeDataIsRecorded(long pointer, int bytes, long timestampNs);
}
