package org.webrtc.audio;

import android.os.Process;
import java.util.concurrent.locks.LockSupport;

/** Drive each half of libwebrtc at 100 Hz independent of modem and Android mixer writes. */
final class DigitalAudioClock {
    static final int SAMPLES = 480;
    static final int BYTES = SAMPLES * 2;
    static final long STEP_NS = 10_000_000L;
    interface Tick { void process(long nowNs); }

    private volatile Thread thread;

    // A suspended process must never deliver a burst of backdated frames.
    static long nextDeadline(long previous, long now) {
        return now - previous >= STEP_NS ? now + STEP_NS : previous + STEP_NS;
    }

    synchronized boolean start(String name, Tick tick) {
        if (thread != null) return thread.isAlive();
        thread = new Thread(() -> {
            Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO);
            long deadline = System.nanoTime();
            while (thread == Thread.currentThread()) {
                long now = System.nanoTime();
                long wait = deadline - now;
                if (wait > 0) {
                    LockSupport.parkNanos(wait);
                    continue;
                }
                tick.process(now);
                deadline = nextDeadline(deadline, now);
            }
        }, name);
        thread.start();
        return true;
    }

    // Native owners may free both the pointer and direct buffer as soon as stop returns.
    synchronized void stop() {
        Thread old = thread;
        thread = null;
        if (old == null) return;
        LockSupport.unpark(old);
        boolean interrupted = false;
        while (old.isAlive()) {
            try { old.join(); }
            catch (InterruptedException e) { interrupted = true; }
        }
        if (interrupted) Thread.currentThread().interrupt();
    }
}
