package com.cellbridge.agent.rtc

import com.cellbridge.agent.audio.CallAudioTap
import com.cellbridge.agent.audio.WavPcmToolkit
import org.webrtc.AudioTrackSink
import java.nio.ByteBuffer
import java.nio.ByteOrder

/** WebRTC's playout thread must never wait on a blocking cellular AudioTrack.write(). */
internal class UplinkPcmQueue(
    private val nowNs: () -> Long = System::nanoTime,
    private val canSend: () -> Boolean = { true },
    private val activeTap: () -> CallAudioTap?
) {
    private val ready = RealtimePcmQueue(nowNs)
    private var staging = ByteArray(0)
    private var stagedBytes = 0
    private var firstSampleNs = 0L
    private var downsampler: UplinkDownsampler? = null
    private var skipped = 0
    private var skippedUs = 0L
    @Volatile private var generation = Any()
    private var stagedFor: CallAudioTap? = null
    @Volatile var diagnostics: TxWindows? = null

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
    fun detach(endSession: Boolean = false): AudioTrackSink? {
        val previous = sink
        sink = null
        reset(null, endSession)
        return previous
    }

    private fun reset(tap: CallAudioTap?, endSession: Boolean = false) {
        generation = Any()
        ready.clear(endSession)
        skippedUs = 0
        if (endSession) skipped = 0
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
        if (!canSend()) {
            if (stagedFor != null) reset(null)
            if (rate > 0 && samples in 1..rate) {
                skippedUs += samples.toLong() * 1_000_000 / rate
                skipped += (skippedUs / 20_000).toInt()
                skippedUs %= 20_000
            }
            return
        }
        val tap = activeTap()?.takeIf { it.isRunning }
        if (tap !== stagedFor) reset(tap)
        val timing = diagnostics?.timing
        if (tap == null || staging.isEmpty()) {
            if (timing != null && rate > 0 && samples in 1..rate && bits == 16 &&
                channels in 1..2 && samples * 2L * channels <= audio.remaining()
            ) {
                timing.sink.mark(nowNs())
                timing.unavailableNs.addAndGet(samples.toLong() * 1_000_000_000L / rate)
            }
            return
        }
        if (bits != 16 || channels !in 1..2 || rate <= 0 || samples <= 0 ||
            samples * 2L * channels > audio.remaining()
        ) {
            // A truncated callback must not shift the byte alignment of all later PCM.
            stagedBytes = 0
            downsampler = null
            return
        }

        val receivedNs = nowNs()
        timing?.sink?.mark(receivedNs)
        if (stagedBytes > 0 && receivedNs - firstSampleNs > RealtimePcmQueue.MAX_AGE_NS) {
            // Never pair half a frame from before a playout stall with fresh audio.
            stagedBytes = 0
            downsampler = null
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
            if (stagedBytes == 0) firstSampleNs = receivedNs
            val count = minOf(staging.size - stagedBytes, pcm.size - offset)
            System.arraycopy(pcm, offset, staging, stagedBytes, count)
            offset += count
            stagedBytes += count
            if (stagedBytes != staging.size) continue

            val frame = staging.copyOf()
            stagedBytes = 0
            val token = generation
            timing?.frames?.mark(nowNs())
            ready.offer(firstSampleNs) {
                // A worker can already have dequeued this write when the track or tap is
                // replaced. Always write through the original tap, never a newly selected one.
                if (token === generation && source === sink && canSend() && activeTap() === tap && tap.isRunning) {
                    val written = tap.writeUplinkFrame(frame)
                    if (written) timing?.writes?.mark(nowNs())
                    written
                } else null
            }
        }
    }

    @Synchronized
    fun flush() = reset(null)

    fun takeWrite(): Runnable = ready.take()
    @Synchronized
    fun snapshot(): RealtimePcmQueue.Sample = ready.snapshot().copy(skipped = skipped)
    val queuedFrames: Int get() = ready.size
}
