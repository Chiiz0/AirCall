package com.cellbridge.agent

import com.cellbridge.agent.audio.WavPcmToolkit
import com.cellbridge.agent.hardware.BatteryChargePolicy
import com.cellbridge.agent.hardware.ChargeAction
import com.cellbridge.agent.proto.v1.Envelope
import com.cellbridge.agent.proto.v1.SmsInbound
import com.cellbridge.agent.sms.SmsDeduplicator
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files

class CellBridgeUnitTests {

    @Test
    fun testWav20msFramingAndRoundtrip() {
        assertEquals(1920, WavPcmToolkit.frameBytesForRate(48000))
        assertEquals(640, WavPcmToolkit.frameBytesForRate(16000))

        val tmpWav: File = Files.createTempFile("probe_dl_", ".wav").toFile()
        try {
            WavPcmToolkit.StreamingWavWriter(tmpWav, 48000).use { writer ->
                for (i in 0L until 10L) {
                    val frame = WavPcmToolkit.generateSineFrame(48000, 440.0, i, amplitude = 0.5)
                    assertTrue(WavPcmToolkit.computeRms(frame) > 0.30)
                    writer.writePcm(frame)
                }
            }
            val readBack = WavPcmToolkit.readWavFrames(tmpWav, 48000)
            assertEquals(10, readBack.size)
            assertEquals(1920, readBack.first().size)
            assertTrue(WavPcmToolkit.computeRms(readBack.first()) > 0.30)
        } finally {
            tmpWav.delete()
        }
    }

    @Test
    fun testSms5SecondWindowDeduplicator() {
        val dedup = SmsDeduplicator()
        val body = "【中国移动】验证码 591024，5分钟内有效。"

        // Initial broadcast hit at t = 4900ms (bucket 0)
        assertTrue(dedup.shouldAccept("+8610086", body, 4900L))

        // Duplicate ContentObserver hit 300ms later at t = 5200ms (bucket 1 boundary!) without +86 prefix
        assertFalse(dedup.shouldAccept("10086", body, 5200L))

        // Distinct new OTP > 5 seconds later at t = 11000ms must be accepted
        assertTrue(dedup.shouldAccept("10086", body, 11000L))
    }

    @Test
    fun testOplusBatteryHysteresisAndThermalCutoff() {
        // >= 55% suspends charging
        val dHigh = BatteryChargePolicy.evaluate(55, 34.0f, limitEnabled = true, currentlyBypassActive = false)
        assertEquals(ChargeAction.DISABLE_CHARGING, dHigh.action)
        assertFalse(dHigh.thermalEmergency)

        // 50% holds current state (hysteresis deadband)
        val dMid = BatteryChargePolicy.evaluate(50, 34.0f, limitEnabled = true, currentlyBypassActive = true)
        assertEquals(ChargeAction.KEEP_CURRENT, dMid.action)

        // <= 45% and safe temp resumes charging
        val dLow = BatteryChargePolicy.evaluate(45, 35.0f, limitEnabled = true, currentlyBypassActive = true)
        assertEquals(ChargeAction.ENABLE_CHARGING, dLow.action)

        // >= 42.0°C triggers immediate thermal cutoff regardless of SOC
        val dHot = BatteryChargePolicy.evaluate(30, 42.3f, limitEnabled = true, currentlyBypassActive = false)
        assertEquals(ChargeAction.DISABLE_CHARGING, dHot.action)
        assertTrue(dHot.thermalEmergency)
    }

    @Test
    fun testProtobufLiteEnvelopeRoundtrip() {
        val env = Envelope.newBuilder()
            .setSeq(42L)
            .setType("sms.inbound")
            .setSmsInbound(
                SmsInbound.newBuilder()
                    .setMsgId("uuid-1")
                    .setSubId(2)
                    .setSender("95555")
                    .setBody("OTP 123456")
                    .build()
            )
            .build()

        val parsed = Envelope.parseFrom(env.toByteArray())
        assertEquals(42L, parsed.seq)
        assertEquals("95555", parsed.smsInbound.sender)
        assertEquals("OTP 123456", parsed.smsInbound.body)
    }
}
