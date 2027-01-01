package com.cellbridge.agent.rtc

import com.cellbridge.agent.audio.WavPcmToolkit
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class UplinkDownsamplerTest {
    @Test
    fun preserveSpeechAndSuppressFoldedEnergy() {
        for (rate in listOf(8_000, 16_000, 32_000)) {
            fun gain(frequency: Double): Double {
                val filter = UplinkDownsampler(rate)
                val tone = WavPcmToolkit.generateSineFrame(48_000, frequency, 0L)
                filter.convert(tone) // Exclude only the initial filter transient.
                val pcm = filter.convert(tone)
                assertEquals(WavPcmToolkit.frameBytesForRate(rate), pcm.size)
                return WavPcmToolkit.computeRms(pcm) / WavPcmToolkit.computeRms(tone)
            }
            assertEquals(1.0, gain(1_000.0), 0.01)
            assertEquals(1.0, gain(3_000.0), 0.02)
            // These tones would alias back into the transmitted band without a low-pass.
            assertTrue(gain(rate * 0.625) < 0.01)
        }
    }

    @Test
    fun shortCallbacksPreserveFilterPhaseAndExactFrameCount() {
        val pcm = WavPcmToolkit.generateSineFrame(48_000, 1_713.0, 0L)
        for (rate in listOf(8_000, 16_000, 32_000)) {
            val filter = UplinkDownsampler(rate)
            val parts = pcm.asList().chunked(74).map { filter.convert(it.toByteArray()) }
            assertArrayEquals(UplinkDownsampler(rate).convert(pcm), parts.fold(ByteArray(0), ByteArray::plus))
        }
    }
}
