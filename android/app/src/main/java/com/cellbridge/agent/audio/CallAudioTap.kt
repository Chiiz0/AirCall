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
 * Pure Kotlin PCM16 & RIFF WAV utilities used by WebRTC 20ms framing, Phase 0 ADB WAV verification,
 * and Phase 3 remote audio loopback diagnostics.
 */
object WavPcmToolkit {

    const val FRAME_DURATION_MS = 20

    /**
     * Exact byte size of one 20ms mono 16-bit PCM frame (e.g. 1920 bytes @ 48kHz, 640 bytes @ 16kHz).
     */
    fun frameBytesForRate(sampleRateHz: Int): Int = (sampleRateHz / (1000 / FRAME_DURATION_MS)) * 2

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
     * Reads mono 16-bit PCM payload from a standard 44-byte RIFF WAV file, chunked into 20ms frames.
     */
    fun readWavFrames(file: File, targetSampleRateHz: Int): List<ByteArray> {
        if (!file.exists() || file.length() <= 44L) return emptyList()
        val raw = file.readBytes()
        // Locate "data" chunk dynamically in case optional chunks (LIST/JUNK) precede it.
        var offset = 12
        var dataStart = 44
        var dataLen = raw.size - 44
        while (offset + 8 <= raw.size) {
            val id = String(raw, offset, 4, Charsets.US_ASCII)
            val chunkSize = ByteBuffer.wrap(raw, offset + 4, 4).order(ByteOrder.LITTLE_ENDIAN).int
            if (id == "data" && chunkSize >= 0 && offset + 8 <= raw.size) {
                dataStart = offset + 8
                dataLen = chunkSize.coerceAtMost(raw.size - dataStart)
                break
            }
            if (chunkSize < 0) break
            offset += 8 + chunkSize + (chunkSize and 1)
        }

        val frameBytes = frameBytesForRate(targetSampleRateHz)
        val frames = ArrayList<ByteArray>((dataLen / frameBytes) + 1)
        var pos = dataStart
        val end = (dataStart + dataLen).coerceAtMost(raw.size)
        while (pos < end) {
            val frame = ByteArray(frameBytes)
            val toCopy = (end - pos).coerceAtMost(frameBytes)
            System.arraycopy(raw, pos, frame, 0, toCopy)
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
