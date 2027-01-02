package com.cellbridge.agent

import android.app.Activity
import android.telephony.TelephonyManager
import com.cellbridge.agent.audio.WavPcmToolkit
import com.cellbridge.agent.config.GatewayConfig
import com.cellbridge.agent.config.ProvisionJsonParser
import com.cellbridge.agent.hardware.BatteryChargePolicy
import com.cellbridge.agent.hardware.ChargeAction
import com.cellbridge.agent.hardware.ChargeControlCatalog
import com.cellbridge.agent.hardware.SimStateMonitor
import com.cellbridge.agent.proto.v1.CallHold
import com.cellbridge.agent.proto.v1.CallShieldPolicy
import com.cellbridge.agent.proto.v1.Envelope
import com.cellbridge.agent.proto.v1.SimShieldRule
import com.cellbridge.agent.proto.v1.SmsInbound
import com.cellbridge.agent.shield.CallShieldEngine
import com.cellbridge.agent.shield.OemHarassmentSnapshot
import com.cellbridge.agent.shield.OemHarassmentSyncBridge
import com.cellbridge.agent.signaling.ControlFrameReplayBuffer
import com.cellbridge.agent.signaling.SignalingClient
import com.cellbridge.agent.sms.DualSimSmsSender
import com.cellbridge.agent.sms.SmsDeduplicator
import com.cellbridge.agent.sms.SmsDeliveryStatusReceiver
import com.cellbridge.agent.telecom.BridgeInCallService
import com.cellbridge.agent.telecom.DualSimTelecomController
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files

class CellBridgeUnitTests {

    @Test
    fun testWav20msFramingAndRoundtrip() {
        assertEquals(1920, WavPcmToolkit.frameBytesForRate(48000))
        assertEquals(1280, WavPcmToolkit.frameBytesForRate(32000))
        assertEquals(640, WavPcmToolkit.frameBytesForRate(16000))
        assertEquals(320, WavPcmToolkit.frameBytesForRate(8000))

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
    fun test16kHzAnd48kHzResamplerAndCrossRateWavRead() {
        val frame48k = WavPcmToolkit.generateSineFrame(48000, 440.0, 0, amplitude = 0.5)
        val down16k = WavPcmToolkit.resamplePcm16Mono(frame48k, 48000, 16000)
        assertEquals(640, down16k.size)
        assertTrue(WavPcmToolkit.computeRms(down16k) > 0.30)

        val up48k = WavPcmToolkit.resamplePcm16Mono(down16k, 16000, 48000)
        assertEquals(1920, up48k.size)
        assertTrue(WavPcmToolkit.computeRms(up48k) > 0.28)

        // Verify 32kHz (SWB) & 8kHz (NB) resampling for MediaTek / Samsung / legacy baseband HALs
        val down32k = WavPcmToolkit.resamplePcm16Mono(frame48k, 48000, 32000)
        assertEquals(1280, down32k.size)
        assertTrue(WavPcmToolkit.computeRms(down32k) > 0.28)
        val down8k = WavPcmToolkit.resamplePcm16Mono(frame48k, 48000, 8000)
        assertEquals(320, down8k.size)
        assertTrue(WavPcmToolkit.computeRms(down8k) > 0.25)

        // Write a 16kHz WAV file and read it back resampled to 48kHz 20ms frames
        val wav16k: File = Files.createTempFile("probe_16k_", ".wav").toFile()
        try {
            WavPcmToolkit.StreamingWavWriter(wav16k, 16000).use { writer ->
                for (i in 0L until 5L) {
                    writer.writePcm(WavPcmToolkit.generateSineFrame(16000, 440.0, i, amplitude = 0.45))
                }
            }
            val framesAt48k = WavPcmToolkit.readWavFrames(wav16k, 48000)
            assertEquals(5, framesAt48k.size)
            assertEquals(1920, framesAt48k.first().size)
            assertTrue(WavPcmToolkit.computeRms(framesAt48k.first()) > 0.25)
        } finally {
            wav16k.delete()
        }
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

        // <= 45% at exactly 40.0°C waits until strictly < 40.0°C to resume charging
        val dWarm40 = BatteryChargePolicy.evaluate(45, 40.0f, limitEnabled = true, currentlyBypassActive = true)
        assertEquals(ChargeAction.KEEP_CURRENT, dWarm40.action)

        // <= 45% and < 40.0°C resumes charging
        val dLow = BatteryChargePolicy.evaluate(45, 39.5f, limitEnabled = true, currentlyBypassActive = true)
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

        val holdEnv = Envelope.newBuilder()
            .setSeq(43L)
            .setType("call.hold")
            .setCallHold(
                CallHold.newBuilder()
                    .setCallId("call-hold-1")
                    .setOnHold(true)
                    .build()
            )
            .build()
        val parsedHold = Envelope.parseFrom(holdEnv.toByteArray())
        assertTrue(parsedHold.hasCallHold())
        assertEquals("call-hold-1", parsedHold.callHold.callId)
        assertTrue(parsedHold.callHold.onHold)
    }

    @Test
    fun testMultiOemChargeControlCatalogAndPolarity() {
        // 1. Oplus (OnePlus / OPPO / Realme): 1=enable, 0=disable
        val oplus = ChargeControlCatalog.resolveSwitch { it == "/sys/class/oplus_chg/battery/mmi_charging_enable" }
        assertNotNull(oplus)
        assertEquals("1", oplus!!.valueFor(enableCharging = true))
        assertEquals("0", oplus.valueFor(enableCharging = false))
        assertTrue(oplus.isBypassActiveForRawValue("0"))
        assertFalse(oplus.isBypassActiveForRawValue("1"))

        // 2. Xiaomi / Qualcomm QCOM-Battery input_suspend: 0=enable, 1=disable (inverted polarity!)
        val xiaomi = ChargeControlCatalog.resolveSwitch { it == "/sys/class/qcom-battery/input_suspend" }
        assertNotNull(xiaomi)
        assertEquals("0", xiaomi!!.valueFor(enableCharging = true))
        assertEquals("1", xiaomi.valueFor(enableCharging = false))
        assertTrue(xiaomi.isBypassActiveForRawValue("1"))
        assertFalse(xiaomi.isBypassActiveForRawValue("0"))

        // 3. Google Pixel charger charge_disable: 0=enable, 1=disable
        val pixel = ChargeControlCatalog.resolveSwitch { it == "/sys/devices/platform/soc/soc:google,charger/charge_disable" }
        assertNotNull(pixel)
        assertEquals("0", pixel!!.valueFor(enableCharging = true))
        assertEquals("1", pixel.valueFor(enableCharging = false))

        // 4. Samsung OneUI batt_slate_mode: 0=enable, 1=disable
        val samsung = ChargeControlCatalog.resolveSwitch { it == "/sys/class/power_supply/battery/batt_slate_mode" }
        assertNotNull(samsung)
        assertEquals("0", samsung!!.valueFor(enableCharging = true))
        assertEquals("1", samsung.valueFor(enableCharging = false))

        // 5. Custom override spec takes precedence over catalog
        val custom = ChargeControlCatalog.resolveSwitch(
            customSpec = "/sys/kernel/custom_chg/stop_charge:0:1",
            pathExists = { true }
        )
        assertNotNull(custom)
        assertEquals("Custom Override", custom!!.vendorProfile)
        assertEquals("0", custom.enableValue)
        assertEquals("1", custom.disableValue)

        // 6. Unsupported kernel returns null cleanly (graceful fallback to 42°C alert only)
        assertNull(ChargeControlCatalog.resolveSwitch(pathExists = { false }))
    }

    @Test
    fun testAndroidProvisionJsonBundleParser() {
        val sampleJson = """
            {
              "ws_url": "wss://bridge.example.com:8443/ws?role=android&device_id=android-gateway",
              "bearer_token": "tok-secret-123",
              "ca_pem": "-----BEGIN CERTIFICATE-----\nMIIBCA==\n-----END CERTIFICATE-----\n",
              "client_cert_pem": "-----BEGIN CERTIFICATE-----\nMIICCA==\n-----END CERTIFICATE-----\n",
              "client_key_pem": "-----BEGIN PRIVATE KEY-----\nMIGHAg==\n-----END PRIVATE KEY-----\n",
              "charge_node_spec": "/sys/class/qcom-battery/input_suspend:0:1"
            }
        """.trimIndent()

        val bundle = ProvisionJsonParser.parse(sampleJson)
        assertNotNull(bundle)
        assertEquals("wss://bridge.example.com:8443/ws?role=android&device_id=android-gateway", bundle!!.wsUrl)
        assertEquals("tok-secret-123", bundle.bearerToken)
        assertEquals("/sys/class/qcom-battery/input_suspend:0:1", bundle.customChargeNodeSpec)
        assertTrue(bundle.caPem!!.contains("-----BEGIN CERTIFICATE-----\nMIIBCA==\n"))
        assertTrue(bundle.clientKeyPem!!.contains("-----BEGIN PRIVATE KEY-----\nMIGHAg==\n"))

        assertNull(ProvisionJsonParser.parse("""{"ws_url": "   "}"""))
        assertNull(ProvisionJsonParser.parse("not-json"))
    }

    @Test
    fun testSignalingDeviceIdExtractionAndDynamicRewrite() {
        // Generic android-gateway placeholder automatically adopts hardware model ID
        val genericUrl = "wss://bridge.example.com:8443/ws?role=android&device_id=android-gateway"
        val resolved = SignalingClient.resolveDeviceIdFromUrl(genericUrl, "pixel-8-pro")
        assertEquals("pixel-8-pro", resolved)
        assertEquals(
            "wss://bridge.example.com:8443/ws?role=android&device_id=pixel-8-pro",
            SignalingClient.rewriteGenericDeviceIdInUrl(genericUrl, resolved)
        )

        // Explicit custom device_id set by user is preserved verbatim
        val customUrl = "wss://bridge.example.com:8443/ws?role=android&device_id=xiaomi14-work"
        assertEquals("xiaomi14-work", SignalingClient.resolveDeviceIdFromUrl(customUrl, "pixel-8-pro"))
    }

    @Test
    fun testOtaEnrollmentLinkAndBaseUrlNormalization() {
        assertEquals("https://203.0.113.10:8443", GatewayConfig.normalizeEnrollServerBaseUrl("203.0.113.10"))
        assertEquals("https://bridge.example.com:9443", GatewayConfig.normalizeEnrollServerBaseUrl("wss://bridge.example.com:9443/ws"))

        val deepLink = "cellbridge://enroll?server=https%3A%2F%2F203.0.113.10%3A8443&code=CB-1234-5678-ABCD-EF01&ca_fp=deadbeef99"
        val parsed = GatewayConfig.parseEnrollmentInput(deepLink)
        assertNotNull(parsed)
        assertEquals("https://203.0.113.10:8443", parsed!!.serverUrl)
        assertEquals("CB-1234-5678-ABCD-EF01", parsed.code)
        assertEquals("deadbeef99", parsed.caFingerprintHex)

        val manual = GatewayConfig.parseEnrollmentInput("203.0.113.10", "CB-AAAA-BBBB-CCCC-DDDD")
        assertNotNull(manual)
        assertEquals("https://203.0.113.10:8443", manual!!.serverUrl)
        assertEquals("CB-AAAA-BBBB-CCCC-DDDD", manual.code)

        // Dual-Node CN + Global enrollment link & sibling WS URL synthesis
        val dualLink = "cellbridge://enroll?server=https%3A%2F%2Fcn.bridge.example.com%3A8443&alt_server=https%3A%2F%2Fglobal.bridge.example.com%3A9443&code=CB-1111-2222-3333-4444&ca_fp=aabb1122"
        val dualParsed = GatewayConfig.parseEnrollmentInput(dualLink)
        assertNotNull(dualParsed)
        assertEquals("https://cn.bridge.example.com:8443", dualParsed!!.serverUrl)
        assertEquals("https://global.bridge.example.com:9443", dualParsed.altServerUrl)

        val synthSibling = GatewayConfig.buildSiblingWsUrl(
            "wss://cn.bridge.example.com:8443/ws?role=android&device_id=oneplus-phb110",
            "https://global.bridge.example.com:9443"
        )
        assertEquals(
            "wss://global.bridge.example.com:9443/ws?role=android&device_id=oneplus-phb110",
            synthSibling
        )

        val distinctEps = GatewayConfig.buildDistinctEndpointList(
            "wss://cn.bridge.example.com:8443/ws?role=android&device_id=oneplus-phb110",
            "global.bridge.example.com:9443"
        )
        assertEquals(2, distinctEps.size)
        assertTrue(distinctEps[1].startsWith("wss://global.bridge.example.com:9443/ws"))
    }

    @Test
    fun testPendingOutboundCallCorrelationAndTtlExpiry() {
        BridgeInCallService.registerPendingOutboundCall("call-out-1", "+86 138-0013-8000")
        // Unrelated manual number on handset does NOT hijack pending bridged callId
        assertNull(BridgeInCallService.consumeMatchingPendingOutboundCallId("10086"))
        // Matching number (even without +86 prefix) consumes call-out-1 exactly once
        assertEquals("call-out-1", BridgeInCallService.consumeMatchingPendingOutboundCallId("13800138000"))
        assertNull(BridgeInCallService.consumeMatchingPendingOutboundCallId("13800138000"))

        // Stale pending call (>15s) expires cleanly so later manual calls get fresh UUIDs
        BridgeInCallService.registerPendingOutboundCall("call-out-stale", "10010")
        val expiredNow = System.currentTimeMillis() + 20_000L
        assertNull(BridgeInCallService.consumeMatchingPendingOutboundCallId("10010", nowMs = expiredNow))
    }

    @Test
    fun testOutboundSmsMsgIdAtMostOnceDeduplication() {
        val uniqueId = "sms-out-dedup-${System.nanoTime()}"
        assertTrue(DualSimSmsSender.markRecentlySubmitted(uniqueId))
        // Second retry of the exact same msgId is rejected to prevent duplicate carrier transmission
        assertFalse(DualSimSmsSender.markRecentlySubmitted(uniqueId))
        // Distinct msgId and blank fallback IDs continue normally
        assertTrue(DualSimSmsSender.markRecentlySubmitted("$uniqueId-second"))
        assertTrue(DualSimSmsSender.markRecentlySubmitted(""))
    }

    @Test
    fun testControlFrameReplayBufferFifoCapacityAndTtlPruning() {
        val buf = ControlFrameReplayBuffer(maxFrames = 3, ttlMs = 10_000L)
        val baseNow = 1_730_000_100_000L

        val expiredFrame = Envelope.newBuilder().setType("call.hangup").setTimestampMs(baseNow - 25_000L).build()
        val f1 = Envelope.newBuilder().setType("sms.send_result").setMsgId("f1").setTimestampMs(baseNow - 2_000L).build()
        val f2 = Envelope.newBuilder().setType("call.state_changed").setMsgId("f2").setTimestampMs(baseNow - 1_500L).build()
        val f3 = Envelope.newBuilder().setType("call.hangup").setMsgId("f3").setTimestampMs(baseNow - 1_000L).build()
        val f4 = Envelope.newBuilder().setType("device.command_result").setMsgId("f4").setTimestampMs(baseNow - 500L).build()

        buf.enqueue(expiredFrame, nowMs = baseNow - 20_000L)
        buf.enqueue(f1, nowMs = baseNow)
        buf.enqueue(f2, nowMs = baseNow)
        buf.enqueue(f3, nowMs = baseNow)
        buf.enqueue(f4, nowMs = baseNow) // Evicts f1 due to maxFrames=3

        val drained = buf.drainFresh(nowMs = baseNow)
        assertEquals(listOf("f2", "f3", "f4"), drained.map { it.msgId })
        assertTrue(buf.drainFresh(nowMs = baseNow).isEmpty())
    }

    @Test
    fun testStrictInCallTargetResolutionAndMultilineBannerEnrollExtraction() {
        // 1. Stale hangup/reject for ended call-OLD MUST NOT fall back to killing live call-ACTIVE!
        val liveCalls = listOf("call-ACTIVE")
        assertNull(BridgeInCallService.resolveTargetKey("call-OLD", liveCalls))
        assertEquals("call-ACTIVE", BridgeInCallService.resolveTargetKey("call-ACTIVE", liveCalls))
        assertNull(BridgeInCallService.resolveTargetKey("", liveCalls))

        // 2. Multi-line copied SSH/Docker banner extracts embedded cellbridge://enroll URI cleanly
        val banner = """
            ================================================================================
             CellBridge Self-Hosted Relay — One-Step Device Pairing (Valid 30m0s)
             [iPhone App Store] Scan QR below, copy link, or enter Server + Pairing Code:
               cellbridge://enroll?ca_fp=aabbcc11&code=CB-1122-3344-5566-7788&server=https%3A%2F%2F198.51.100.9%3A8443
            ================================================================================
        """.trimIndent()
        val parsed = GatewayConfig.parseEnrollmentInput(banner)
        assertNotNull(parsed)
        assertEquals("https://198.51.100.9:8443", parsed!!.serverUrl)
        assertEquals("CB-1122-3344-5566-7788", parsed.code)
        assertEquals("aabbcc11", parsed.caFingerprintHex)
    }

    @Test
    fun testColonDeviceTreeSysfsSecurityAndDualSimHandleAntiCrossMatch() {
        // 1. Device-tree paths containing colons & commas (e.g. Pixel / QCOM soc:google,charger) must remain intact!
        val pixelExplicit = ChargeControlCatalog.parseCustomSpec(
            "/sys/devices/platform/soc/soc:google,charger/charge_disable:0:1"
        )
        assertNotNull(pixelExplicit)
        assertEquals("/sys/devices/platform/soc/soc:google,charger/charge_disable", pixelExplicit!!.sysfsPath)
        assertEquals("0", pixelExplicit.enableValue)
        assertEquals("1", pixelExplicit.disableValue)

        val pixelImplicit = ChargeControlCatalog.parseCustomSpec(
            "/sys/devices/platform/soc/soc:google,charger/charge_disable"
        )
        assertNotNull(pixelImplicit)
        assertEquals("/sys/devices/platform/soc/soc:google,charger/charge_disable", pixelImplicit!!.sysfsPath)
        assertEquals("0", pixelImplicit.enableValue)
        assertEquals("1", pixelImplicit.disableValue)

        // Path traversal or shell injection characters MUST be rejected
        assertNull(ChargeControlCatalog.parseCustomSpec("/sys/class/../etc/passwd:1:0"))
        assertNull(ChargeControlCatalog.parseCustomSpec("/sys/class/power_supply/foo';reboot;':1:0"))

        // 2. Dual-SIM PhoneAccountHandle matching: subId=1 MUST NOT false-match "12" or SIM2's 20-digit ICCID containing '1'!
        val iccidHandles = listOf(
            "89860199998888777766" to -1, // SIM2 ICCID (contains '1', listed first!)
            "89860022223333444455" to -1  // SIM1 ICCID
        )
        val matchedByIccid = DualSimTelecomController.selectBestHandleIndex(
            targetSubId = 1,
            targetIccid = "89860022223333444455",
            fallbackOrderIndex = 0,
            totalSubs = 2,
            handleCandidates = iccidHandles
        )
        assertEquals(1, matchedByIccid)

        val numericHandles = listOf("12" to -1, "sub_1" to -1)
        val matchedByToken = DualSimTelecomController.selectBestHandleIndex(
            targetSubId = 1,
            targetIccid = "",
            fallbackOrderIndex = 0,
            totalSubs = 2,
            handleCandidates = numericHandles
        )
        assertEquals(1, matchedByToken)
    }

    @Test
    fun missingSimDoesNotDialAnotherSubscription() {
        assertNull(DualSimTelecomController.selectBestHandleIndex(2, "", 1, 2, listOf("1" to 1)))
        assertNull(DualSimTelecomController.selectBestHandleIndex(2, "", 1, 2,
            listOf("sub_2" to 1, "sub_3" to 3)))
        assertEquals(1, DualSimTelecomController.selectBestHandleIndex(2, "", 1, 2,
            listOf("first" to 1, "second" to 2)))
    }

    @Test
    fun testExplicitSmsSubscriptionNeverFallsBackAfterSimSwap() {
        assertEquals(5, DualSimSmsSender.selectEffectiveSmsSubId(5, listOf(3, 5), 3))
        assertEquals(0, DualSimSmsSender.selectEffectiveSmsSubId(0, listOf(3, 0), 3))
        assertNull(DualSimSmsSender.selectEffectiveSmsSubId(1, listOf(3, 5), 3))
        assertNull(DualSimSmsSender.selectEffectiveSmsSubId(1, listOf(4, 6), -1))
        assertNull(DualSimSmsSender.selectEffectiveSmsSubId(5, emptyList(), 5))
        assertEquals(5, DualSimSmsSender.selectEffectiveSmsSubId(-1, listOf(3, 5), 5))
        assertEquals(3, DualSimSmsSender.selectEffectiveSmsSubId(-1, listOf(3, 5), -1))
        assertNull(DualSimSmsSender.selectEffectiveSmsSubId(-1, emptyList(), -1))
    }

    @Test
    fun testCarrierTpStatusAndDualSimWifiNetworkType() {
        // GSM 03.40 TP-Status classification on ACTION_SMS_DELIVERED (where resultCode is always RESULT_OK!)
        assertEquals(
            SmsDeliveryStatusReceiver.CarrierReportOutcome.DELIVERED,
            SmsDeliveryStatusReceiver.classifyCarrierDeliveryStatus(Activity.RESULT_OK, 0x00)
        )
        assertEquals(
            SmsDeliveryStatusReceiver.CarrierReportOutcome.PENDING,
            SmsDeliveryStatusReceiver.classifyCarrierDeliveryStatus(Activity.RESULT_OK, 0x21)
        )
        assertEquals(
            SmsDeliveryStatusReceiver.CarrierReportOutcome.FAILED,
            SmsDeliveryStatusReceiver.classifyCarrierDeliveryStatus(Activity.RESULT_OK, 0x40)
        )
        assertEquals(
            SmsDeliveryStatusReceiver.CarrierReportOutcome.FAILED,
            SmsDeliveryStatusReceiver.classifyCarrierDeliveryStatus(Activity.RESULT_CANCELED, null)
        )

        // 3. Dual-SIM gateway on Wi-Fi (dataNetType = UNKNOWN) still resolves 5G NR / 4G LTE accurately
        assertEquals(
            TelephonyManager.NETWORK_TYPE_NR,
            SimStateMonitor.resolveBestNetworkType(
                dataNetType = TelephonyManager.NETWORK_TYPE_UNKNOWN,
                voiceNetType = TelephonyManager.NETWORK_TYPE_LTE,
                regTechs = listOf(TelephonyManager.NETWORK_TYPE_LTE, TelephonyManager.NETWORK_TYPE_NR)
            )
        )
        assertEquals(
            TelephonyManager.NETWORK_TYPE_LTE,
            SimStateMonitor.resolveBestNetworkType(
                dataNetType = TelephonyManager.NETWORK_TYPE_UNKNOWN,
                voiceNetType = TelephonyManager.NETWORK_TYPE_LTE,
                regTechs = emptyList()
            )
        )

        // 4. International roaming CS/CSFB SIM (e.g. RedPocket roaming on China Mobile without IMS VoLTE) stays healthy
        assertTrue(
            SimStateMonitor.isSimRadioHealthy(
                inService = true,
                volteRegistered = false,
                everHadVolte = false,
                hasCsVoiceOrRoamingReg = true
            )
        )
        // VoLTE-only SIM that previously registered IMS VoLTE and lost it without CS voice triggers 180s recovery
        assertFalse(
            SimStateMonitor.isSimRadioHealthy(
                inService = true,
                volteRegistered = false,
                everHadVolte = true,
                hasCsVoiceOrRoamingReg = false
            )
        )
        assertFalse(
            SimStateMonitor.isSimRadioHealthy(
                inService = false,
                volteRegistered = false,
                everHadVolte = false,
                hasCsVoiceOrRoamingReg = false
            )
        )

        // 5. Roaming carrier label combines custom SIM display name and visited network
        assertEquals(
            "RedPocket (China Mobile)",
            DualSimTelecomController.formatSimCarrierLabel("RedPocket", "China Mobile", "SIM1")
        )
        assertEquals(
            "China Mobile",
            DualSimTelecomController.formatSimCarrierLabel("SIM 1", "China Mobile", "SIM1")
        )
    }

    @Test
    fun testUniversalCrossRomCallShieldEngine() {
        val contactHashes = CallShieldEngine.contactNumberHashes("+86 181-6525-1159")
        assertTrue(contactHashes.isNotEmpty())
        assertEquals(16, contactHashes.first().length)

        val policy = CallShieldEngine.sanitizePolicy(
            CallShieldPolicy.newBuilder()
                .setEnabled(true)
                .addSimRules(
                    SimShieldRule.newBuilder()
                        .setSlotIndex(0)
                        .setSubId(10)
                        .setEnabled(true)
                        .setBlockAllIncoming(true)
                        .build()
                )
                .addSimRules(
                    SimShieldRule.newBuilder()
                        .setSlotIndex(1)
                        .setSubId(2)
                        .setEnabled(true)
                        .setBlockAllIncoming(false)
                        .setBlockAnonymous(true)
                        .setBlockMarketing(true)
                        .setBlockVirtualOperators(true)
                        .setBlockInternational(true)
                        .setBlockStrangers(false)
                        .setAllowRepeatedCalls(true)
                        .setQuietHoursEnabled(true)
                        .setQuietStartMinute(23 * 60)
                        .setQuietEndMinute(8 * 60)
                        .build()
                )
                .addWhitelistNumbers("13900001111")
                .addBlacklistNumbers("18800009999")
                .addBlockedPrefixes("0216*")
                .addAllContactHashes(contactHashes)
                .build()
        )

        val dayMin = 14 * 60
        val nightMin = 1 * 60 + 30

        // SIM 1 (slot 0) blocks all incoming except whitelist, completely isolated from SIM 2
        val sim1Blocked = CallShieldEngine.evaluatePure(policy, 0, 10, "+16505559876", true, dayMin)
        assertTrue(sim1Blocked.blocked)
        assertEquals("BLOCK_ALL", sim1Blocked.rule)

        val sim1Whitelist = CallShieldEngine.evaluatePure(policy, 0, 10, "+8613900001111", false, nightMin)
        assertFalse(sim1Whitelist.blocked)

        // SIM 2 (slot 1): 5-digit bank 95555 passes, 8-digit 95213488 marketing blocked
        assertFalse(CallShieldEngine.evaluatePure(policy, 1, 2, "95555", false, dayMin).blocked)
        val mkt = CallShieldEngine.evaluatePure(policy, 1, 2, "95213488", false, dayMin)
        assertTrue(mkt.blocked)
        assertEquals("MARKETING_95_400", mkt.rule)

        // Virtual operator, international, custom prefix, blacklist, quiet hours & 3-min repeat breakthrough
        assertEquals("VIRTUAL_CARRIER", CallShieldEngine.evaluatePure(policy, 1, 2, "17188889999", false, dayMin).rule)
        assertEquals("INTERNATIONAL", CallShieldEngine.evaluatePure(policy, 1, 2, "+85261234567", false, dayMin).rule)
        assertEquals("PREFIX:0216", CallShieldEngine.evaluatePure(policy, 1, 2, "02161234567", false, dayMin).rule)
        assertEquals("BLACKLIST", CallShieldEngine.evaluatePure(policy, 1, 2, "18800009999", true, dayMin).rule)
        assertEquals("QUIET_HOURS", CallShieldEngine.evaluatePure(policy, 1, 2, "13611112222", false, nightMin).rule)
        assertFalse(CallShieldEngine.evaluatePure(policy, 1, 2, "13611112222", true, nightMin).blocked)
    }

    @Test
    fun testOemHarassmentSyncBridgeBitmaskAndMerge() {
        // 1. ColorOS Dual-SIM bitmask encoding & SIM2-inherits-SIM1 flag (`sim2UsesSim1 = true`)
        assertEquals(0, OemHarassmentSyncBridge.encodeDualSimMask(slot0 = false, slot1 = false))
        assertEquals(1, OemHarassmentSyncBridge.encodeDualSimMask(slot0 = true, slot1 = false))
        assertEquals(2, OemHarassmentSyncBridge.encodeDualSimMask(slot0 = false, slot1 = true))
        assertEquals(3, OemHarassmentSyncBridge.encodeDualSimMask(slot0 = true, slot1 = true))

        // When sim2UsesSim1 = true (ColorOS default shareMask=3), slot 1 inherits bit 1 from slot 0
        assertTrue(OemHarassmentSyncBridge.evalDualSimBit(mask = 1, slotIndex = 1, sim2UsesSim1 = true))
        // When sim2UsesSim1 = false (CellBridge decoupled shareMask=1), slot 1 reads bit 2 independently!
        assertFalse(OemHarassmentSyncBridge.evalDualSimBit(mask = 1, slotIndex = 1, sim2UsesSim1 = false))
        assertTrue(OemHarassmentSyncBridge.evalDualSimBit(mask = 2, slotIndex = 1, sim2UsesSim1 = false))

        // 2. Merging live ColorOS snapshot (`bl_list` + `romupdate_bl_list` + per-SIM switches) preserves
        // CellBridge-exclusive capabilities (`contactHashes` from iPhone + `blockInternational`).
        val contactHashes = CallShieldEngine.contactNumberHashes("+8618165251159")
        val basePolicy = CallShieldEngine.sanitizePolicy(
            CallShieldPolicy.newBuilder()
                .setEnabled(true)
                .setUpdatedAtMs(1_735_000_000_000L)
                .addSimRules(
                    CallShieldEngine.defaultSimRule(0, 10).toBuilder()
                        .setBlockAllIncoming(false)
                        .build()
                )
                .addSimRules(
                    CallShieldEngine.defaultSimRule(1, 2).toBuilder()
                        .setBlockInternational(true)
                        .build()
                )
                .addAllContactHashes(contactHashes)
                .build()
        )

        val colorOsSnap = OemHarassmentSnapshot(
            colorOsAvailable = true,
            colorOsListQuerySucceeded = true,
            slot0BlockAll = true,
            slot1BlockAll = false,
            slot0BlockStrangers = false,
            slot1BlockStrangers = true,
            slot0BlockAnonymous = true,
            slot1BlockAnonymous = true,
            slot0BlockMarkedSpam = true,
            slot1BlockMarkedSpam = true,
            slot0AllowRepeated = true,
            slot1AllowRepeated = false,
            slot0QuietHoursEnabled = false,
            slot1QuietHoursEnabled = true,
            slot0QuietStartMin = 23 * 60,
            slot0QuietEndMin = 8 * 60,
            slot1QuietStartMin = 22 * 60 + 30,
            slot1QuietEndMin = 7 * 60 + 30,
            blacklistNumbers = listOf("+86 400-800-9999", "17012349999"),
            romUpdateBlacklistNumbers = listOf("4008009999", "95299999"),
            whitelistNumbers = listOf("+8618165251159", "95555"),
            blockedPrefixes = listOf("952", "0216")
        )

        val merged = OemHarassmentSyncBridge.mergeOemSnapshotIntoPolicy(basePolicy, colorOsSnap)
        assertTrue(merged.enabled)
        // Contact hashes and SIM 2 `blockInternational` are preserved intact
        assertEquals(contactHashes, merged.contactHashesList)
        val r0 = merged.simRulesList.first { it.slotIndex == 0 }
        val r1 = merged.simRulesList.first { it.slotIndex == 1 }
        assertTrue(r0.blockAllIncoming)
        assertFalse(r1.blockAllIncoming)
        assertTrue(r1.blockStrangers)
        assertTrue(r1.blockInternational)
        assertFalse(r1.allowRepeatedCalls)
        assertTrue(r1.quietHoursEnabled)
        assertEquals(22 * 60 + 30, r1.quietStartMinute)
        assertEquals(7 * 60 + 30, r1.quietEndMinute)

        // Normalized deduplication between `bl_list` ("+86 400-800-9999") and `romupdate_bl_list` ("4008009999")
        assertEquals(3, merged.blacklistNumbersCount)
        assertTrue(merged.blacklistNumbersList.contains("95299999"))
        assertEquals(listOf("+8618165251159", "95555"), merged.whitelistNumbersList)
        assertEquals(listOf("952", "0216"), merged.blockedPrefixesList)

        // Semantic signature ignores formatting differences ("+86 400-800-9999" vs "4008009999") and `updatedAtMs`
        val reformattedClone = merged.toBuilder()
            .setUpdatedAtMs(merged.updatedAtMs + 99_999L)
            .clearBlacklistNumbers()
            .addAllBlacklistNumbers(listOf("4008009999", "17012349999", "95299999"))
            .build()
        assertEquals(
            OemHarassmentSyncBridge.policySemanticSignature(merged),
            OemHarassmentSyncBridge.policySemanticSignature(reformattedClone)
        )

        // 3. Pure AOSP mode (`colorOsAvailable = false`) merges AOSP `BlockedNumberContract` numbers without touching SIM rules
        val aospSnap = colorOsSnap.copy(
            colorOsAvailable = false,
            colorOsListQuerySucceeded = false,
            blacklistNumbers = listOf("17100001111")
        )
        val aospMerged = OemHarassmentSyncBridge.mergeOemSnapshotIntoPolicy(merged, aospSnap, unionWithExistingBase = true)
        assertEquals(4, aospMerged.blacklistNumbersCount)
        assertTrue(aospMerged.blacklistNumbersList.contains("17100001111"))

        // 4. 3-Way Delta Sync (`applyOemDeltaToPolicy`): when `colorOsListQuerySucceeded = false`
        //    (e.g. without OPLUS_COMPONENT_SAFE), live ColorOS -> AOSP BlockedNumberContract additions & deletions
        //    and Settings.Global per-SIM toggles sync cleanly while preserving iPhone whitelist & prefixes!
        val prevNoBlAccess = colorOsSnap.copy(
            colorOsListQuerySucceeded = false,
            aospBlockedQuerySucceeded = true,
            slot1BlockStrangers = false,
            blacklistNumbers = listOf("4008009999"),
            romUpdateBlacklistNumbers = emptyList(),
            whitelistNumbers = emptyList(),
            blockedPrefixes = emptyList()
        )
        val startPolicy = merged.toBuilder()
            .clearSimRules()
            .addSimRules(r0)
            .addSimRules(r1.toBuilder().setBlockStrangers(false).build())
            .clearBlacklistNumbers()
            .addBlacklistNumbers("4008009999")
            .clearWhitelistNumbers()
            .addAllWhitelistNumbers(listOf("+8618165251159", "95555"))
            .clearBlockedPrefixes()
            .addBlockedPrefixes("952")
            .build()

        // User adds 17012349999 to ColorOS blacklist and turns ON SIM2 blockStrangers in ColorOS UI
        val currAdded = prevNoBlAccess.copy(
            slot1BlockStrangers = true,
            blacklistNumbers = listOf("4008009999", "17012349999")
        )
        val afterAdd = OemHarassmentSyncBridge.applyOemDeltaToPolicy(startPolicy, prevNoBlAccess, currAdded)
        assertTrue(afterAdd.simRulesList.first { it.slotIndex == 1 }.blockStrangers)
        assertEquals(listOf("4008009999", "17012349999"), afterAdd.blacklistNumbersList)
        assertEquals(listOf("+8618165251159", "95555"), afterAdd.whitelistNumbersList)
        assertEquals(listOf("952"), afterAdd.blockedPrefixesList)

        // User deletes 17012349999 in ColorOS UI and turns OFF SIM2 blockStrangers
        val afterDel = OemHarassmentSyncBridge.applyOemDeltaToPolicy(afterAdd, currAdded, prevNoBlAccess)
        assertFalse(afterDel.simRulesList.first { it.slotIndex == 1 }.blockStrangers)
        assertEquals(listOf("4008009999"), afterDel.blacklistNumbersList)
        assertEquals(listOf("+8618165251159", "95555"), afterDel.whitelistNumbersList)
        assertEquals(listOf("952"), afterDel.blockedPrefixesList)

        // 5. Plan C Cloud Lookup Eligibility: contacts, whitelist, repeat calls, and locally-blocked calls
        //    take the 0ms fast path (`eligibleForCloudLookup = false`); only unknown strangers query Cloud DB!
        val cloudReadyPolicy = afterDel.toBuilder()
            .setCloudLookupEnabled(true)
            .setFederatedLearningEnabled(true)
            .build()
        val dayMin = 15 * 60
        // Synced iPhone contact (+8618165251159) -> 0ms allow, no cloud lookup needed
        val evalContact = CallShieldEngine.evaluateDetailedPure(cloudReadyPolicy, 1, 2, "18165251159", false, dayMin)
        assertFalse(evalContact.decision.blocked)
        assertFalse(evalContact.eligibleForCloudLookup)

        // Whitelisted 95555 -> 0ms allow, no cloud lookup needed
        val evalWhite = CallShieldEngine.evaluateDetailedPure(cloudReadyPolicy, 1, 2, "95555", false, dayMin)
        assertFalse(evalWhite.decision.blocked)
        assertFalse(evalWhite.eligibleForCloudLookup)

        // When allowRepeatedCalls=false (from colorOsSnap), repeated stranger call STILL queries Cloud DB!
        val evalRepeatDisallowed = CallShieldEngine.evaluateDetailedPure(cloudReadyPolicy, 1, 2, "13699887766", true, dayMin)
        assertTrue(evalRepeatDisallowed.eligibleForCloudLookup)

        // When allowRepeatedCalls=true, 3-minute repeated call takes 0ms breakthrough without cloud lookup!
        val repeatAllowedPolicy = cloudReadyPolicy.toBuilder()
            .setSimRules(1, cloudReadyPolicy.getSimRules(1).toBuilder().setAllowRepeatedCalls(true).build())
            .build()
        val evalRepeatAllowed = CallShieldEngine.evaluateDetailedPure(repeatAllowedPolicy, 1, 2, "13699887766", true, dayMin)
        assertFalse(evalRepeatAllowed.decision.blocked)
        assertFalse(evalRepeatAllowed.eligibleForCloudLookup)

        // Unknown first-time stranger -> eligible for <=240ms real-time Cloud Spam Intelligence lookup!
        val evalStranger = CallShieldEngine.evaluateDetailedPure(cloudReadyPolicy, 1, 2, "13699887766", false, dayMin)
        assertFalse(evalStranger.decision.blocked)
        assertTrue(evalStranger.eligibleForCloudLookup)
    }
}
