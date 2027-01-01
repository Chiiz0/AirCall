package com.cellbridge.agent.audio

import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.PI
import kotlin.math.sin
import kotlin.math.sqrt

/**
 * Unified pure-digital cellular audio tap contract for Qualcomm SM8550 (AudioReach AGM+PAL).
 * Strictly forbids legacy tinyalsa / tinymix mixer hacks.
 */
interface CallAudioTap {
    val strategyName: String
    val sampleRateHz: Int
    val isRunning: Boolean
    val isUplinkReady: Boolean
        get() = isRunning
    val downlinkSource: Int?
        get() = null
    val consecutiveReadErrors: Int
        get() = 0

    /**
     * Starts full-duplex 20ms PCM16 mono capture (baseband RX -> [onDownlinkFrame])
     * and playback (WebRTC remote RX -> [writeUplinkFrame] -> baseband TX).
     */
    fun start(sampleRateHz: Int = 48000, onDownlinkFrame: (ByteArray) -> Unit): Boolean

    /**
     * Injects a 20ms 16-bit little-endian mono PCM frame into the cellular uplink path.
     */
    fun writeUplinkFrame(pcm20ms: ByteArray): Boolean

    /**
     * Stops digital capture/injection and restores AudioManager routing state.
     */
    fun stop()
}

/**
 * Pure Kotlin PCM16 & RIFF WAV utilities used by WebRTC 20ms framing, 16kHz <-> 48kHz resampling,
 * Phase 0 ADB WAV verification, and Phase 3 remote audio loopback diagnostics.
 */
object WavPcmToolkit {

    const val FRAME_DURATION_MS = 20

    /**
     * Exact byte size of one 20ms mono 16-bit PCM frame (e.g. 1920 bytes @ 48kHz, 640 bytes @ 16kHz).
     */
    fun frameBytesForRate(sampleRateHz: Int): Int = (sampleRateHz / (1000 / FRAME_DURATION_MS)) * 2

    /**
     * Resamples mono 16-bit little-endian PCM between arbitrary sample rates (e.g. 16000Hz <-> 48000Hz)
     * with anti-aliased averaging on decimation and linear interpolation on upsampling.
     */
    fun resamplePcm16Mono(pcm16Le: ByteArray, srcRateHz: Int, dstRateHz: Int): ByteArray {
        if (srcRateHz <= 0 || dstRateHz <= 0 || srcRateHz == dstRateHz || pcm16Le.size < 2) {
            return pcm16Le
        }
        val inSamples = pcm16Le.size / 2
        val outSamples = ((inSamples.toLong() * dstRateHz) / srcRateHz).toInt().coerceAtLeast(1)
        val srcBuf = ByteBuffer.wrap(pcm16Le).order(ByteOrder.LITTLE_ENDIAN)
        val samples = ShortArray(inSamples) { srcBuf.short }
        val outBuf = ByteBuffer.allocate(outSamples * 2).order(ByteOrder.LITTLE_ENDIAN)

        if (dstRateHz < srcRateHz && srcRateHz % dstRateHz == 0) {
            // Exact integer decimation (e.g. 48000 -> 16000 = 3:1 box filter)
            val factor = srcRateHz / dstRateHz
            for (i in 0 until outSamples) {
                val start = i * factor
                var acc = 0
                var count = 0
                for (k in 0 until factor) {
                    val idx = start + k
                    if (idx < inSamples) {
                        acc += samples[idx].toInt()
                        count++
                    }
                }
                val avg = if (count > 0) (acc / count) else 0
                outBuf.putShort(avg.coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt()).toShort())
            }
        } else {
            // Linear interpolation (e.g. 16000 -> 48000 = 1:3 smooth upsampling)
            val ratio = srcRateHz.toDouble() / dstRateHz.toDouble()
            for (i in 0 until outSamples) {
                val srcPos = i * ratio
                val idx0 = srcPos.toInt().coerceIn(0, inSamples - 1)
                val idx1 = (idx0 + 1).coerceIn(0, inSamples - 1)
                val frac = srcPos - idx0
                val interpolated = samples[idx0] * (1.0 - frac) + samples[idx1] * frac
                outBuf.putShort(
                    interpolated.toInt().coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt()).toShort()
                )
            }
        }
        return outBuf.array()
    }

    /**
     * Computes normalized RMS amplitude in [0.0, 1.0] for a little-endian PCM16 frame.
     */
    fun computeRms(pcm16Le: ByteArray, length: Int = pcm16Le.size): Double {
        val sampleCount = length / 2
        if (sampleCount <= 0) return 0.0
        var sumSq = 0.0
        var idx = 0
        while (idx + 1 < length) {
            val lo = pcm16Le[idx].toInt() and 0xFF
            val hi = pcm16Le[idx + 1].toInt()
            val sample = ((hi shl 8) or lo).toShort().toDouble() / 32768.0
            sumSq += sample * sample
            idx += 2
        }
        return sqrt(sumSq / sampleCount)
    }

    /**
     * Synthesizes a clean dual-tone sine wave (e.g. 440Hz + 660Hz) in 20ms PCM16LE frames
     * when /data/local/tmp/test_tone.wav is not pre-staged during Phase 0 testing.
     */
    fun generateSineFrame(
        sampleRateHz: Int,
        freqHz: Double,
        phaseIndex: Long,
        amplitude: Double = 0.35
    ): ByteArray {
        val bytesPerFrame = frameBytesForRate(sampleRateHz)
        val samples = bytesPerFrame / 2
        val buf = ByteBuffer.allocate(bytesPerFrame).order(ByteOrder.LITTLE_ENDIAN)
        val baseSample = phaseIndex * samples
        for (i in 0 until samples) {
            val t = (baseSample + i).toDouble() / sampleRateHz.toDouble()
            val value = (sin(2.0 * PI * freqHz * t) * amplitude * 32767.0).toInt()
                .coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt()).toShort()
            buf.putShort(value)
        }
        return buf.array()
    }

    /**
     * Reads 16-bit PCM payload from a RIFF WAV file, downmixing stereo if needed and resampling to
     * [targetSampleRateHz] before slicing into exact 20ms mono frames.
     */
    fun readWavFrames(file: File, targetSampleRateHz: Int): List<ByteArray> {
        if (!file.exists() || file.length() <= 44L) return emptyList()
        val raw = file.readBytes()
        var offset = 12
        var wavSampleRate = targetSampleRateHz
        var wavChannels = 1
        var dataStart = 44
        var dataLen = (raw.size - 44).coerceAtLeast(0)

        while (offset + 8 <= raw.size) {
            val id = String(raw, offset, 4, Charsets.US_ASCII)
            val chunkSize = ByteBuffer.wrap(raw, offset + 4, 4).order(ByteOrder.LITTLE_ENDIAN).int
            if (chunkSize < 0) break
            if (id == "fmt " && chunkSize >= 16 && offset + 24 <= raw.size) {
                val fmtBuf = ByteBuffer.wrap(raw, offset + 8, 16).order(ByteOrder.LITTLE_ENDIAN)
                fmtBuf.short // audioFormat
                wavChannels = fmtBuf.short.toInt().coerceAtLeast(1)
                wavSampleRate = fmtBuf.int.takeIf { it > 0 } ?: targetSampleRateHz
            } else if (id == "data" && offset + 8 <= raw.size) {
                dataStart = offset + 8
                dataLen = chunkSize.coerceAtMost(raw.size - dataStart)
                break
            }
            offset += 8 + chunkSize + (chunkSize and 1)
        }

        val end = (dataStart + dataLen).coerceAtMost(raw.size)
        val rawPcm = raw.copyOfRange(dataStart, end)
        val monoPcm = if (wavChannels <= 1) {
            rawPcm
        } else {
            val frameCount = rawPcm.size / (wavChannels * 2)
            val inBuf = ByteBuffer.wrap(rawPcm).order(ByteOrder.LITTLE_ENDIAN)
            val outBuf = ByteBuffer.allocate(frameCount * 2).order(ByteOrder.LITTLE_ENDIAN)
            for (i in 0 until frameCount) {
                var sum = 0
                for (ch in 0 until wavChannels) {
                    sum += inBuf.short.toInt()
                }
                outBuf.putShort((sum / wavChannels).toShort())
            }
            outBuf.array()
        }
        val resampled = resamplePcm16Mono(monoPcm, wavSampleRate, targetSampleRateHz)

        val frameBytes = frameBytesForRate(targetSampleRateHz)
        val frames = ArrayList<ByteArray>((resampled.size / frameBytes) + 1)
        var pos = 0
        while (pos < resampled.size) {
            val frame = ByteArray(frameBytes)
            val toCopy = (resampled.size - pos).coerceAtMost(frameBytes)
            System.arraycopy(resampled, pos, frame, 0, toCopy)
            frames.add(frame)
            pos += toCopy
        }
        return frames
    }

    /**
     * Streaming RIFF PCM16 mono WAV writer that updates RIFF & data chunk sizes on [close].
     */
    class StreamingWavWriter(file: File, private val sampleRateHz: Int) : AutoCloseable {
        private val raf: RandomAccessFile
        private var dataBytesWritten: Long = 0

        init {
            file.parentFile?.mkdirs()
            if (file.exists()) file.delete()
            raf = RandomAccessFile(file, "rw")
            raf.write(buildWavHeader(sampleRateHz, 0))
        }

        @Synchronized
        fun writePcm(pcm16Le: ByteArray, length: Int = pcm16Le.size) {
            if (length <= 0) return
            raf.write(pcm16Le, 0, length)
            dataBytesWritten += length
        }

        @Synchronized
        override fun close() {
            val clampedData = dataBytesWritten.coerceAtMost(Int.MAX_VALUE.toLong()).toInt()
            raf.seek(0)
            raf.write(buildWavHeader(sampleRateHz, clampedData))
            raf.close()
        }

        companion object {
            fun buildWavHeader(sampleRateHz: Int, dataLenBytes: Int): ByteArray {
                val byteRate = sampleRateHz * 1 * 2 // mono * 16-bit
                return ByteBuffer.allocate(44).order(ByteOrder.LITTLE_ENDIAN).apply {
                    put("RIFF".toByteArray(Charsets.US_ASCII))
                    putInt(36 + dataLenBytes)
                    put("WAVE".toByteArray(Charsets.US_ASCII))
                    put("fmt ".toByteArray(Charsets.US_ASCII))
                    putInt(16) // PCM fmt chunk size
                    putShort(1) // AudioFormat = 1 (Linear PCM)
                    putShort(1) // NumChannels = 1 (Mono)
                    putInt(sampleRateHz)
                    putInt(byteRate)
                    putShort(2) // BlockAlign = 2 bytes
                    putShort(16) // BitsPerSample = 16
                    put("data".toByteArray(Charsets.US_ASCII))
                    putInt(dataLenBytes)
                }.array()
            }
        }
    }
}
