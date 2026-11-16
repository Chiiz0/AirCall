import CellBridgeCore
import Foundation
import Testing

@Suite("CellBridge iOS Core Shared Suite")
struct CellBridgeCoreTests {

    @Test("AES-256-GCM SMS payload encryption and decryption")
    func testSmsCryptoRoundtrip() throws {
        let keyData = Data((0..<32).map { UInt8($0) })
        let original = DecryptedSMSPayload(
            msg_id: "sms-uuid-99",
            sub_id: 2,
            slot_index: 1,
            sim_label: "SIM2 中国联通",
            sender: "95555",
            body: "【招商银行】您的验证码是 849201，请勿泄露给他人。",
            timestamp_ms: 1730001234567
        )

        let sealedB64 = try SmsCrypto.encrypt(payload: original, keyData: keyData)
        #expect(!sealedB64.contains("849201"))

        let opened = try SmsCrypto.decrypt(combinedBase64: sealedB64, keyData: keyData)
        #expect(opened == original)
    }

    @Test("OTP regex extraction across Chinese and English templates")
    func testOtpExtraction() {
        #expect(OtpExtractor.extract(from: "【招商银行】您的验证码是 849201，5分钟内有效。") == "849201")
        #expect(OtpExtractor.extract(from: "Your Google verification code is 583920.") == "583920")
        #expect(OtpExtractor.extract(from: "739104 是您的动态码，切勿告知他人。") == "739104")
        #expect(OtpExtractor.extract(from: "[Alipay] OTP: 9102") == "9102")
        #expect(OtpExtractor.extract(from: "尊敬的客户，您本月话费账单已出，消费 58 元。") == nil)
    }

    @Test("SQLite WAL shared store persistence and delivery status updates")
    func testLocalBridgeStore() {
        let tempDB = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb_test_\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: tempDB) }

        let store = LocalBridgeStore(customPath: tempDB)
        store.upsertInboundSMS(
            msgId: "in-1",
            subId: 1,
            slotIndex: 0,
            simLabel: "SIM1 移动",
            sender: "10086",
            body: "您的登录校验码：482910",
            timestampMs: 1_700_000_001_000
        )

        store.insertOutboundSMS(
            msgId: "out-1",
            subId: 1,
            slotIndex: 0,
            simLabel: "SIM1 移动",
            recipient: "10086",
            body: "CXLL",
            timestampMs: 1_700_000_002_000
        )
        store.updateDeliveryStatus(msgId: "out-1", status: .delivered)

        let items = store.loadAllMessages()
        #expect(items.count == 2)
        #expect(items[0].extractedOtp == "482910")
        #expect(items[0].isRead == false)
        #expect(items[1].deliveryStatus == .delivered)

        store.markConversationRead(peerNumber: "10086")
        let updated = store.loadAllMessages()
        #expect(updated[0].isRead == true)
    }

    @Test("Go protojson snake_case & stringified uint64 Envelope compatibility")
    func testProtoJsonCompatibility() throws {
        let goProtoJSON = """
        {
          "seq": "77",
          "ack": "12",
          "msg_id": "env-001",
          "type": "call.hangup",
          "timestamp_ms": "1730000099999",
          "sender_role": "DEVICE_ROLE_SERVER",
          "call_hangup": {
            "call_id": "call-abc",
            "reason": "HANGUP_REASON_REMOTE_CANCEL",
            "detail": "caller hung up early"
          }
        }
        """
        let decoded = try JSONDecoder().decode(BridgeEnvelope.self, from: Data(goProtoJSON.utf8))
        #expect(decoded.seq?.value == 77)
        #expect(decoded.ack?.value == 12)
        #expect(decoded.timestamp_ms?.value == 1730000099999)
        #expect(decoded.call_hangup?.reason == .remoteCancel)
    }
}
