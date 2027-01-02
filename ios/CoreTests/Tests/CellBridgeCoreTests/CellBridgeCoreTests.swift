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
        #expect(OtpExtractor.extract(from: "G-582910 is your Google verification code.") == "582910")
        #expect(OtpExtractor.extract(from: "739104 是您的动态码，切勿告知他人。") == "739104")
        #expect(OtpExtractor.extract(from: "[Alipay] OTP: 9102") == "9102")
        #expect(OtpExtractor.extract(from: "【12306】您的登录授权码为 618293，请勿转发。") == "618293")
        #expect(OtpExtractor.extract(from: "【工商银行】短信口令：402918，序号02。") == "402918")
        // Reject false positives on postal/zip/unicode/error codes
        #expect(OtpExtractor.extract(from: "尊敬的客户，您本月话费账单已出，消费 58 元。") == nil)
        #expect(OtpExtractor.extract(from: "Shipping address zipcode: 94043, CA.") == nil)
        #expect(OtpExtractor.extract(from: "Gateway request failed with Error code: 5002.") == nil)
        #expect(OtpExtractor.extract(from: "Encoded using unicode 2026 table.") == nil)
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

        // Verify EmitUnpopulated:false zero-value omission resilience (private caller_number="", sub_id=0, unknown enum)
        let sparseJSON = """
        {
          "type": "call.inbound_ringing",
          "sender_role": "FUTURE_UNKNOWN_ROLE",
          "call_inbound_ringing": {
            "call_id": "call-private-caller"
          }
        }
        """
        let sparseDecoded = try JSONDecoder().decode(BridgeEnvelope.self, from: Data(sparseJSON.utf8))
        #expect(sparseDecoded.sender_role == .unspecified)
        #expect(sparseDecoded.call_inbound_ringing?.caller_number == "未知号码")
    }

    @Test("Store >500 message latest-window retention, +86 normalization, and credentials.env parser")
    func testLargeStoreRetentionAndNormalization() {
        #expect(PhoneNumberNormalizer.normalize("+86 138-0013-8000") == "13800138000")
        #expect(PhoneNumberNormalizer.normalize("008613800138000") == "13800138000")

        let parsedEnv = SharedKeychain.parseCredentialsEnv("""
        # Sample credentials.env
        CELLBRIDGE_IOS_JWT=header.payload.signature
        CELLBRIDGE_SMS_AES_KEY_B64=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
        """)
        #expect(parsedEnv.jwt == "header.payload.signature")
        #expect(parsedEnv.aesKeyB64 == "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=")

        let tempDB = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb_large_\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: tempDB) }

        let store = LocalBridgeStore(customPath: tempDB)
        for idx in 1...520 {
            store.upsertInboundSMS(
                msgId: "msg-\(idx)",
                subId: 1,
                slotIndex: 0,
                simLabel: "SIM1",
                sender: idx % 2 == 0 ? "+8613800138000" : "13800138000",
                body: "Message #\(idx)",
                timestampMs: Int64(1_700_000_000_000 + idx * 1000)
            )
        }
        store.insertOutboundSMS(
            msgId: "out-queued-1",
            subId: 2,
            slotIndex: 1,
            simLabel: "SIM2",
            recipient: "+86 138 0013 8000",
            body: "Quick reply while offline",
            timestampMs: 1_700_001_000_000
        )

        let window = store.loadAllMessages(limit: 500)
        #expect(window.count == 500)
        // Must contain the NEWEST 500 messages in chronological order (ending with out-queued-1), never truncating new SMS!
        #expect(window.first?.msgId == "msg-22")
        #expect(window.last?.msgId == "out-queued-1")
        #expect(window.last?.peerNumber == "13800138000")
        #expect(window.last?.recipient == "+8613800138000")

        let queued = store.loadQueuedOutboundSMS()
        #expect(queued.count == 1)
        #expect(queued.first?.msgId == "out-queued-1")
        #expect(queued.first?.recipient == "+8613800138000")
        #expect(queued.first?.subId == 2)
        store.updateDeliveryStatus(msgId: "out-queued-1", status: .failed)
        #expect(store.loadAllMessages(limit: 1).first?.recipient == "+8613800138000")
    }

    @Test("Provisioning bundle parser, Root CA PEM/DER extraction, CallHold, ContactResolver, and SQLite CallLogs")
    func testProvisioningCallHoldContactsAndCallLogs() throws {
        let fakeDER = Data([0x30, 0x82, 0x01, 0x0A, 0x02, 0x03, 0x01, 0x00, 0x01])
        let fakePEM = """
        -----BEGIN CERTIFICATE-----
        \(fakeDER.base64EncodedString())
        -----END CERTIFICATE-----
        """
        let extractedDERs = SharedKeychain.parsePEMCertificates(fakePEM)
        #expect(extractedDERs == [fakeDER])

        let caB64 = Data(fakePEM.utf8).base64EncodedString()
        let pairURL = "cellbridge://pair?wss=wss%3A%2F%2Fbridge.example.com%3A8443%2Fws%3Frole%3Dios&jwt=h.p.s&aes=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB%3D&ca_b64=\(caB64.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!)"
        let fromLink = SharedKeychain.parseProvisioningPayload(pairURL)
        #expect(fromLink.wssURL == "wss://bridge.example.com:8443/ws?role=ios")
        #expect(fromLink.jwt == "h.p.s")
        #expect(fromLink.aesKeyB64 == "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=")
        #expect(fromLink.rootCAPEM?.contains("-----BEGIN CERTIFICATE-----") == true)

        let fromJSON = SharedKeychain.parseProvisioningPayload("""
        {
          "wss_url": "wss://10.0.0.2:8443/ws?role=ios&format=json",
          "ios_jwt": "jwt.1.2",
          "sms_aes_b64": "CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC=",
          "ca_pem": "-----BEGIN CERTIFICATE-----\\n\(fakeDER.base64EncodedString())\\n-----END CERTIFICATE-----"
        }
        """)
        #expect(fromJSON.wssURL == "wss://10.0.0.2:8443/ws?role=ios&format=json")
        #expect(fromJSON.jwt == "jwt.1.2")
        #expect(fromJSON.aesKeyB64 == "CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC=")
        #expect(SharedKeychain.parsePEMCertificates(fromJSON.rootCAPEM ?? "") == [fakeDER])

        // CallHold JSON wire roundtrip
        var holdEnv = BridgeEnvelope(type: "call.hold")
        holdEnv.call_hold = CallHoldWire(call_id: "call-hold-99", on_hold: true)
        let holdData = try JSONEncoder().encode(holdEnv)
        let decodedHold = try JSONDecoder().decode(BridgeEnvelope.self, from: holdData)
        #expect(decodedHold.call_hold?.call_id == "call-hold-99")
        #expect(decodedHold.call_hold?.on_hold == true)

        // ContactResolver +86 / formatting normalization & live mapping updates
        let resolver = ContactResolver()
        resolver.registerCustomMappings(["+86 139-1234-5678": "张三"])
        #expect(resolver.displayName(for: "13912345678") == "张三")
        #expect(resolver.displayName(for: "008613912345678") == "张三")
        #expect(resolver.displayName(for: "10086") == nil)
        resolver.registerCustomMappings(["13912345678": "张三(工作号)"])
        #expect(resolver.displayName(for: "+86 139 1234 5678") == "张三(工作号)")

        // Durable CallLogs + unreadInboundCount + deleteConversation
        let tempDB = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb_calls_\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: tempDB) }

        let store = LocalBridgeStore(customPath: tempDB)
        store.upsertInboundSMS(
            msgId: "u-1",
            subId: 1,
            slotIndex: 0,
            simLabel: "SIM1",
            sender: "+8613912345678",
            body: "你好",
            timestampMs: 1_700_000_010_000
        )
        #expect(store.unreadInboundCount() == 1)
        store.markAllInboundRead()
        #expect(store.unreadInboundCount() == 0)
        store.deleteConversation(peerNumber: "13912345678")
        #expect(store.loadAllMessages().isEmpty)

        store.upsertCallLogs([
            CallLogEntryWire(
                call_id: "call-1",
                direction: "inbound",
                sub_id: 1,
                slot_index: 0,
                sim_label: "SIM1 移动",
                remote_number: "+8613912345678",
                final_state: .ended,
                hangup_reason: .normalClearing,
                started_at_ms: 1_700_000_100_000,
                answered_at_ms: 1_700_000_103_000,
                ended_at_ms: 1_700_000_160_000
            )
        ])
        let loadedCalls = store.loadRecentCalls()
        #expect(loadedCalls.count == 1)
        #expect(loadedCalls.first?.remote_number == "+8613912345678")
        #expect(loadedCalls.first?.hangup_reason == .normalClearing)

        // Heartbeat ping/pong wire roundtrip for liveness & RTT telemetry
        let pongJSON = """
        {
          "seq": "105",
          "ack": "22",
          "type": "pong",
          "heartbeat": {
            "client_time_ms": "1730000100000",
            "server_time_ms": "1730000100018"
          }
        }
        """
        let pongEnv = try JSONDecoder().decode(BridgeEnvelope.self, from: Data(pongJSON.utf8))
        #expect(pongEnv.type == "pong")
        #expect(pongEnv.heartbeat?.client_time_ms?.value == 1_730_000_100_000)
        #expect(pongEnv.heartbeat?.server_time_ms?.value == 1_730_000_100_018)

        store.clearAllLocalData()
        #expect(store.loadRecentCalls().isEmpty)
        #expect(store.loadAllMessages().isEmpty)
    }

    @Test("E2EE PushKit VoIP AES-256-GCM cipher and OTA cellbridge://enroll descriptor parser")
    func testE2EEVoIPCryptoAndEnrollmentDescriptorParser() throws {
        let keyData = Data((0..<32).map { UInt8(255 - $0) })
        let voip = DecryptedVoIPPayload(
            call_id: "call-voip-e2ee-1",
            caller_number: "+8613800138000",
            caller_name: "李四",
            sub_id: 2,
            slot_index: 1,
            sim_label: "SIM2 联通",
            sdp_offer: "v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\n",
            sent_at_ms: 1_730_009_999_000
        )

        let sealedB64 = try SmsCrypto.encryptVoIP(payload: voip, keyData: keyData)
        #expect(!sealedB64.contains("13800138000"))

        let decrypted = try SmsCrypto.decryptVoIP(combinedBase64: sealedB64, keyData: keyData)
        #expect(decrypted == voip)

        let alertPayload = DecryptedAlertPayload(
            alert_id: "alert-e2ee-1",
            severity: "critical",
            title: "未接来电提醒",
            body: "[SIM1] +8613688889999 来电已挂断",
            timestamp_ms: 1_730_010_000_000
        )
        let sealedAlertB64 = try SmsCrypto.encryptAlert(payload: alertPayload, keyData: keyData)
        #expect(!sealedAlertB64.contains("13688889999"))
        let decAlert = try SmsCrypto.decryptAlert(combinedBase64: sealedAlertB64, keyData: keyData)
        #expect(decAlert == alertPayload)

        let link = "cellbridge://enroll?server=https%3A%2F%2F198.51.100.7%3A8443&code=CB-1111-2222-3333-4444&ca_fp=AA11BB22"
        let desc1 = SharedKeychain.parseEnrollmentDescriptor(serverOrLink: link)
        #expect(desc1?.serverBaseURL == "https://198.51.100.7:8443")
        #expect(desc1?.code == "CB-1111-2222-3333-4444")
        #expect(desc1?.caFingerprintHex == "aa11bb22")

        let desc2 = SharedKeychain.parseEnrollmentDescriptor(serverOrLink: "198.51.100.7", code: "CB-9999-8888-7777-6666")
        #expect(desc2?.serverBaseURL == "https://198.51.100.7:8443")
        #expect(desc2?.code == "CB-9999-8888-7777-6666")
        #expect(desc2?.caFingerprintHex == nil)

        let multiLineBanner = """
        ================================================================================
         CellBridge Self-Hosted Relay — One-Step Device Pairing
           cellbridge://enroll?ca_fp=FF00AA11&code=CB-AAAA-BBBB-CCCC-DDDD&server=https%3A%2F%2F203.0.113.88%3A8443
         █████████████████████
        ================================================================================
        """
        let descFromBanner = SharedKeychain.parseEnrollmentDescriptor(serverOrLink: multiLineBanner)
        #expect(descFromBanner?.serverBaseURL == "https://203.0.113.88:8443")
        #expect(descFromBanner?.code == "CB-AAAA-BBBB-CCCC-DDDD")
        #expect(descFromBanner?.caFingerprintHex == "ff00aa11")

        // Dual-Node CN + Global enrollment link & sibling WSS endpoint deduplication
        let dualEnroll = "cellbridge://enroll?server=https%3A%2F%2Fcn.bridge.example.com%3A8443&alt_server=https%3A%2F%2Fglobal.bridge.example.com%3A9443&code=CB-2222-3333-4444-5555&ca_fp=AA22BB33"
        let dualDesc = SharedKeychain.parseEnrollmentDescriptor(serverOrLink: dualEnroll)
        #expect(dualDesc?.serverBaseURL == "https://cn.bridge.example.com:8443")
        #expect(dualDesc?.altServerBaseURL == "https://global.bridge.example.com:9443")

        let siblingWSS = SharedKeychain.buildSiblingWSSURL(
            primaryWSS: "wss://cn.bridge.example.com:8443/ws?role=ios&format=json&device_id=iphone16",
            siblingBaseURL: "https://global.bridge.example.com:9443"
        )
        #expect(siblingWSS == "wss://global.bridge.example.com:9443/ws?role=ios&format=json&device_id=iphone16")

        let endpoints = SharedKeychain.buildDistinctWSSEndpoints(
            primary: "wss://cn.bridge.example.com:8443/ws?role=ios&format=json",
            secondary: "global.bridge.example.com:9443"
        )
        #expect(endpoints.count == 2)
        #expect(endpoints[1].hasPrefix("wss://global.bridge.example.com:9443/ws"))
    }

    @Test("App Group SQLite bounded retention preserves unread/queued SMS and clearAllLocalData VACUUMs disk")
    func testBoundedSmsRetentionAndForensicVacuumWipe() throws {
        let tempDB = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb_prune_\(UUID().uuidString).sqlite").path
        defer {
            try? FileManager.default.removeItem(atPath: tempDB)
            try? FileManager.default.removeItem(atPath: tempDB + "-wal")
            try? FileManager.default.removeItem(atPath: tempDB + "-shm")
        }

        let store = LocalBridgeStore(customPath: tempDB)

        // 1. Old unread inbound message MUST survive pruning even when older than maxRows!
        store.upsertInboundSMS(
            msgId: "old-unread-1",
            subId: 1,
            slotIndex: 0,
            simLabel: "SIM1",
            sender: "10086",
            body: "SENSITIVE_SECRET_OTP_998877",
            timestampMs: 1_700_000_000_100,
            maxRows: 4
        )

        // 2. Old queued unsent outbound message MUST survive pruning!
        store.insertOutboundSMS(
            msgId: "old-queued-1",
            subId: 1,
            slotIndex: 0,
            simLabel: "SIM1",
            recipient: "10010",
            body: "Unsent queued reply",
            timestampMs: 1_700_000_000_200,
            maxRows: 4
        )

        // 3. Insert 6 read/delivered outbound messages with maxRows = 4 -> oldest 2 read messages get pruned!
        for idx in 1...6 {
            let id = "read-out-\(idx)"
            store.insertOutboundSMS(
                msgId: id,
                subId: 1,
                slotIndex: 0,
                simLabel: "SIM1",
                recipient: "13800138000",
                body: "Delivered msg #\(idx)",
                timestampMs: Int64(1_700_000_001_000 + idx * 1000),
                maxRows: 4
            )
            store.updateDeliveryStatus(msgId: id, status: .delivered)
        }
        // Trigger one more delivered insert to prune the previously delivered overflow rows
        store.insertOutboundSMS(
            msgId: "read-out-7",
            subId: 1,
            slotIndex: 0,
            simLabel: "SIM1",
            recipient: "13800138000",
            body: "Delivered msg #7",
            timestampMs: 1_700_000_009_000,
            maxRows: 4
        )
        store.updateDeliveryStatus(msgId: "read-out-7", status: .delivered)

        let remaining = store.loadAllMessages(limit: 100)
        let ids = Set(remaining.map(\.msgId))
        #expect(ids.contains("old-unread-1"))
        #expect(ids.contains("old-queued-1"))
        #expect(!ids.contains("read-out-1"))
        #expect(!ids.contains("read-out-2"))
        #expect(ids.contains("read-out-7"))

        // 4. clearAllLocalData() MUST wipe rows, truncate WAL, and VACUUM deleted plaintext off freelist pages!
        store.deleteMessage(msgId: "read-out-7")
        #expect(!store.loadAllMessages(limit: 100).contains(where: { $0.msgId == "read-out-7" }))

        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        let refNow = Date(timeIntervalSince1970: 1_730_556_000) // 2024-11-02 14:00:00 UTC
        #expect(BridgeTimestampFormatter.formatListTimestamp(ms: 1_730_552_400_000, now: refNow, calendar: utcCal) == "13:00")
        #expect(BridgeTimestampFormatter.formatListTimestamp(ms: 1_730_466_000_000, now: refNow, calendar: utcCal) == "昨天 13:00")
        #expect(BridgeTimestampFormatter.formatListTimestamp(ms: 1_728_565_200_000, now: refNow, calendar: utcCal) == "10-10 13:00")
        #expect(BridgeTimestampFormatter.formatCallDuration(answeredAtMs: 1_000, endedAtMs: 126_000) == "02:05")
        #expect(BridgeTimestampFormatter.formatCallDuration(answeredAtMs: 0, endedAtMs: 126_000) == nil)

        store.clearAllLocalData()
        #expect(store.loadAllMessages().isEmpty)
        let rawDBBytes = try Data(contentsOf: URL(fileURLWithPath: tempDB))
        #expect(rawDBBytes.range(of: Data("SENSITIVE_SECRET_OTP_998877".utf8)) == nil)
        if let walBytes = try? Data(contentsOf: URL(fileURLWithPath: tempDB + "-wal")) {
            #expect(walBytes.isEmpty)
        }
    }

    @Test("Cross-ROM CallShieldPolicy wire serialization, SHA-256 contact hashes, and SQLite intercept logs")
    func testCallShieldPolicyContactHashesAndInterceptLogs() throws {
        let hashes1 = PhoneNumberNormalizer.contactHashes(for: "+86 181-6525-1159")
        let hashes2 = PhoneNumberNormalizer.contactHashes(for: "18165251159")
        #expect(!hashes1.isEmpty)
        #expect(hashes1.first?.count == 16)
        #expect(hashes1 == hashes2)

        let resolver = ContactResolver()
        resolver.registerCustomMappings(["+86 181-6525-1159": "测试机"])
        let allHashes = resolver.allIndexedContactHashes()
        #expect(allHashes.contains(hashes1[0]))

        let tempDB = FileManager.default.temporaryDirectory
            .appendingPathComponent("cb_shield_\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: tempDB) }

        let store = LocalBridgeStore(customPath: tempDB)
        var policy = CallShieldPolicyWire.defaultPolicy()
        policy.enabled = true
        policy.updateRule(forSlot: 0) { $0.block_all_incoming = true }
        policy.whitelist_numbers = ["95555"]
        policy.blacklist_numbers = ["95213488"]
        policy.blocked_prefixes = ["0216"]
        policy.contact_hashes = allHashes

        store.saveCallShieldPolicy(policy)
        let loadedPolicy = store.loadCallShieldPolicy()
        #expect(loadedPolicy.enabled == true)
        #expect(loadedPolicy.rule(forSlot: 0).block_all_incoming == true)
        #expect(loadedPolicy.rule(forSlot: 1).block_all_incoming == false)
        #expect(loadedPolicy.blocked_prefixes == ["0216"])

        let interceptEntry = CallLogEntryWire(
            call_id: "int-call-1",
            direction: "inbound",
            sub_id: 2,
            slot_index: 1,
            sim_label: "SIM2 中国电信",
            remote_number: "95213488",
            final_state: .ended,
            hangup_reason: .spamIntercepted,
            started_at_ms: 1_798_803_000_000,
            answered_at_ms: 0,
            ended_at_ms: 1_798_803_000_000,
            intercept_rule: "MARKETING_95_400",
            intercept_detail: "营销/客服推销号段拦截"
        )
        store.upsertCallLogs([interceptEntry])
        let calls = store.loadRecentCalls()
        #expect(calls.count == 1)
        #expect(calls[0].isIntercepted == true)
        #expect(calls[0].interceptBadgeLabel == "营销专线")
        #expect(calls[0].intercept_detail == "营销/客服推销号段拦截")

        let cloudMarkEntry = CallLogEntryWire(
            call_id: "int-call-2",
            hangup_reason: .spamIntercepted,
            intercept_rule: "OEM_CLOUD_MARK"
        )
        #expect(cloudMarkEntry.interceptBadgeLabel == "云端标记")

        let fedEntry = CallLogEntryWire(
            call_id: "int-call-3",
            hangup_reason: .spamIntercepted,
            intercept_rule: "CLOUD_INTEL_FEDERATED"
        )
        let feedEntry = CallLogEntryWire(
            call_id: "int-call-4",
            hangup_reason: .spamIntercepted,
            intercept_rule: "CLOUD_INTEL_FEED"
        )
        let webhookEntry = CallLogEntryWire(
            call_id: "int-call-5",
            hangup_reason: .spamIntercepted,
            intercept_rule: "CLOUD_INTEL_WEBHOOK"
        )
        #expect(fedEntry.interceptBadgeLabel == "联邦云库")
        #expect(feedEntry.interceptBadgeLabel == "云端订阅")
        #expect(webhookEntry.interceptBadgeLabel == "实时云查")

        var cloudPol = CallShieldPolicyWire.defaultPolicy()
        cloudPol.remote_feed_urls = ["https://feeds.example.com/spam.txt"]
        cloudPol.cloud_intel_total_count = 1280
        cloudPol.cloud_intel_federated_count = 42
        store.saveCallShieldPolicy(cloudPol)
        let reloadedCloudPol = store.loadCallShieldPolicy()
        #expect(reloadedCloudPol.cloud_lookup_enabled == true)
        #expect(reloadedCloudPol.federated_learning_enabled == true)
        #expect(reloadedCloudPol.remote_feed_urls == ["https://feeds.example.com/spam.txt"])
        #expect(reloadedCloudPol.cloud_intel_total_count == 1280)
    }
}
