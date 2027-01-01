package com.cellbridge.agent.rtc

import com.cellbridge.agent.audio.CallAudioTap
import com.cellbridge.agent.audio.WavPcmToolkit
import org.webrtc.AudioTrackSink
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.ArrayBlockingQueue

/** WebRTC's playout thread must never wait on a blocking cellular AudioTrack.write(). */
internal class UplinkPcmQueue(private val activeTap: () -> CallAudioTap?) {
    private val ready = ArrayBlockingQueue<Runnable>(10)
    private var staging = ByteArray(0)
    private var stagedBytes = 0
    private var downsampler: UplinkDownsampler? = null
    private var stagedFor: CallAudioTap? = null

    @Volatile
    private var sink: AudioTrackSink? = null

    @Synchronized
    fun attach(): AudioTrackSink {
        reset(null)
        return object : AudioTrackSink {
            override fun onData(
                audioData: ByteBuffer, bitsPerSample: Int, sampleRate: Int,
                numberOfChannels: Int, numberOfFrames: Int, absoluteCaptureTimestampMs: Long
            ) = append(this, audioData, bitsPerSample, sampleRate, numberOfChannels, numberOfFrames)
        }.also { sink = it }
    }

    @Synchronized
    fun detach(): AudioTrackSink? {
        val previous = sink
        sink = null
        reset(null)
        return previous
    }

    private fun reset(tap: CallAudioTap?) {
        ready.clear()
        stagedBytes = 0
        downsampler = null
        stagedFor = tap
        staging = if (tap == null) ByteArray(0) else ByteArray(WavPcmToolkit.frameBytesForRate(tap.sampleRateHz))
    }

    @Synchronized
    private fun append(
        source: AudioTrackSink, audio: ByteBuffer, bits: Int, rate: Int, channels: Int, samples: Int
    ) {
        if (source !== sink) return
        val tap = activeTap()?.takeIf { it.isRunning }
        if (tap !== stagedFor) reset(tap)
        if (tap == null || staging.isEmpty()) return
        if (bits != 16 || channels !in 1..2 || rate <= 0 || samples <= 0 ||
            samples * 2L * channels > audio.remaining()
        ) {
            // A truncated callback must not shift the byte alignment of all later PCM.
            stagedBytes = 0
            downsampler = null
            return
        }

        val input = audio.slice().order(ByteOrder.LITTLE_ENDIAN)
        val mono = ByteArray(samples * 2)
        if (channels == 1) {
            input.get(mono)
        } else {
            val output = ByteBuffer.wrap(mono).order(ByteOrder.LITTLE_ENDIAN)
            repeat(samples) { output.putShort(((input.short + input.short) / 2).toShort()) }
        }
        // TX keeps its own sample rate even if the same tap reopens only its RX stream.
        val txRate = tap.sampleRateHz
        val pcm = if (rate == 48_000 && (txRate == 32_000 || txRate == 16_000 || txRate == 8_000)) {
            val filter = downsampler ?: UplinkDownsampler(txRate).also { downsampler = it }
            filter.convert(mono)
        } else {
            downsampler = null
            WavPcmToolkit.resamplePcm16Mono(mono, rate, txRate)
        }
        var offset = 0
        while (offset < pcm.size) {
            val count = minOf(staging.size - stagedBytes, pcm.size - offset)
            System.arraycopy(pcm, offset, staging, stagedBytes, count)
            offset += count
            stagedBytes += count
            if (stagedBytes != staging.size) continue

            val frame = staging.copyOf()
            stagedBytes = 0
            val write = Runnable {
                // A worker can already have dequeued this write when the track or tap is
                // replaced. Always write through the original tap, never a newly selected one.
                if (source === sink && activeTap() === tap && tap.isRunning) tap.writeUplinkFrame(frame)
            }
            if (!ready.offer(write)) {
                ready.poll()
                ready.offer(write)
            }
        }
    }

    fun takeWrite(): Runnable = ready.take()
    val queuedFrames: Int get() = ready.size
}
