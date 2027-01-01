package com.cellbridge.agent.rtc

import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.PI
import kotlin.math.cos
import kotlin.math.roundToInt
import kotlin.math.sin

/**
 * Band-limit 48 kHz WebRTC playout before decimation to a narrow cellular TX.
 * A causal Hamming-windowed sinc carries history across callbacks. The filter
 * adds 12 output samples of delay (at most 1.5 ms). No look-ahead or extra frame.
 */
internal class UplinkDownsampler(private val rate: Int) {
    init { require(rate == 32_000 || rate == 16_000 || rate == 8_000) }

    // Half-sample units preserve the phase even across short callbacks.
    private val step = 96_000 / rate
    private var position = 0
    private val radius = 6 * step
    private val history = ShortArray(2 * radius)
    private var started = false

    // The only fractional position is the half-sample phase at 48 -> 32 kHz.
    private val phases = Array(if (rate == 32_000) 2 else 1) { phase ->
        val taps = DoubleArray(history.size + 1) { k ->
            val x = k - radius - phase * 0.5
            val bandwidth = 0.9 * rate / 48_000
            val sinc = if (x == 0.0) bandwidth else sin(PI * bandwidth * x) / (PI * x)
            sinc * (0.54 + 0.46 * cos(PI * x / radius))
        }
        val sum = taps.sum()
        FloatArray(taps.size) { (taps[it] / sum).toFloat() }
    }

    fun convert(pcm: ByteArray): ByteArray {
        if (pcm.size < 2) return ByteArray(0)
        val input = ByteBuffer.wrap(pcm).order(ByteOrder.LITTLE_ENDIAN).asShortBuffer()
        val count = input.remaining()
        val samples = ShortArray(history.size + count)
        if (!started) {
            history.fill(input.get(0))
            started = true
        }
        history.copyInto(samples)
        input.get(samples, history.size, count)
        samples.copyInto(history, startIndex = count)
        val size = (2 * count - position + step - 1) / step
        val output = ByteBuffer.allocate(size * 2).order(ByteOrder.LITTLE_ENDIAN)
        while (position < 2 * count) {
            val start = position / 2
            val taps = phases[position % 2]
            position += step
            var value = 0f
            for (k in taps.indices) value += taps[k] * samples[start + k]
            output.putShort(value.roundToInt().coerceIn(-32768, 32767).toShort())
        }
        position -= 2 * count
        return output.array()
    }
}
