@testable import CellBridgeCore
import Foundation
import Testing

@Suite("SMS addressing and line selection")
struct SMSRoutingTests {
    @Test("Contact shortcuts keep the chosen gateway subscription and reject a changed or inactive SIM")
    func contactGatewayRoutes() throws {
        let json = """
        [{"sub_id":42,"slot_index":1,"in_service":true},
         {"sub_id":0,"slot_index":0,"in_service":true}]
        """
        var sims = try JSONDecoder().decode([SimCardStatusWire].self, from: Data(json.utf8))
        let lines = SMSRouting.lines(sims)
        let call = try #require(ContactGatewayAction(.call, number: "+86 139-1234-5678", line: lines[1]))
        let sms = try #require(ContactGatewayAction(.sms, number: "010 5555 1111", line: lines[0]))
        #expect(call.purpose == .call && call.number == "+8613912345678")
        #expect(call.line.id == 42 && call.line.slot == 2)
        #expect(sms.purpose == .sms && sms.number == "01055551111")
        #expect(sms.line.id == 0 && sms.line.slot == 1)
        #expect(call.isAvailable(in: sims.reversed()))
        #expect(sms.isAvailable(in: sims))
        #expect(!call.isAvailable(in: []))
        #expect(!call.isAvailable(in: [sims[1]]))
        sims[0].sub_id = 13
        #expect(!call.isAvailable(in: sims))
        sims[0].sub_id = 42
        sims[0].in_service = false
        #expect(!call.isAvailable(in: sims))
        sims[0].in_service = nil
        #expect(!call.isAvailable(in: sims))
        sims[0].in_service = true
        sims[0].slot_index = 0
        #expect(!call.isAvailable(in: sims))
        for invalid in ["", "tel:123", "138****1234", "10086;123", "13912345678,10086"] {
            #expect(ContactGatewayAction(.call, number: invalid, line: lines[0]) == nil)
            #expect(ContactGatewayAction(.sms, number: invalid, line: lines[1]) == nil)
        }
    }

    @Test("Contact card marks only the last line used for that action")
    func lastContactLine() {
        var choices = SIMPreferences()
        choices.select(.call, subID: 7, slot: 1)
        #expect(choices.lastUsedID(for: .sms) == nil)
        choices.select(.sms, subID: 12, slot: 2)
        #expect(choices.lastUsedID(for: .call) == 7)
        #expect(choices.lastUsedID(for: .sms) == 12)
    }

    @Test("Recent calls, inbox and chat share a contact title or a grouped number with an optional region")
    func peerDisplay() {
        let contact = PhonePeerDisplay("13912345678", name: " 林夏 ")
        #expect(contact.title == "林夏")
        #expect(contact.number == "139 1234 5678")
        #expect(contact.region == nil)
        let unknown = PhonePeerDisplay("13912345678", name: " ")
        #expect(unknown.name == nil)
        #expect(unknown.title == "139 1234 5678")
        #expect(unknown.region == "江苏 常州")
        let bank = PhonePeerDisplay("95555", name: nil)
        #expect(bank.title == "95555")
        #expect(bank.region == nil)
    }

    @Test("Recent calls and SMS group only complete mainland mobile numbers")
    func chatNumberDisplay() {
        #expect(PhoneNumberDisplay.grouped("13800138000") == "138 0013 8000")
        #expect(PhoneNumberDisplay.grouped("+8619900010002") == "+86 199 0001 0002")
        #expect(PhoneNumberDisplay.grouped("008613800138000") == "0086 138 0013 8000")
        #expect(PhoneNumberDisplay.grouped("8613800138000") == "86 138 0013 8000")
        for address in ["", "+86", "10086", "10690000889", "138****8000", "Bank13800138000",
                        "+14155552671", "+86 138-0013-8000", "138001380001"] {
            #expect(PhoneNumberDisplay.grouped(address) == address)
        }
    }

    @Test("SMS titles lead with the contact or the original number and omit empty fields")
    func notificationTitles() {
        let sender = "+86 138-0013-8000"
        #expect(SMSRouting.notificationTitle(sender: sender, contactName: " 小杨 ", region: "上海", slotIndex: 1)
                == "小杨 · 卡 2")
        #expect(SMSRouting.notificationTitle(sender: sender, contactName: "  ", region: " 上海 ", slotIndex: 0)
                == "+86 138-0013-8000 · 上海 · 卡 1")
        #expect(SMSRouting.notificationTitle(sender: "0086 13800138000", region: "上海")
                == "0086 13800138000 · 上海")
        #expect(SMSRouting.notificationTitle(sender: sender, region: " ", slotIndex: -1) == sender)
        #expect(SMSRouting.notificationTitle(sender: sender, slotIndex: .max) == sender)
        #expect(SMSRouting.notificationTitle(sender: "Unknown", isFlash: true) == "未知发件人 · 闪信")
        #expect(SMSRouting.notificationTitle(sender: "  ", slotIndex: 0) == "未知发件人 · 卡 1")
        #expect(SMSRouting.notificationTitle(sender: "10086", region: "上海", slotIndex: 1, isFlash: true)
                == "10086 · 卡 2 · 闪信")
    }

    @Test("SMS titles never turn malformed addresses into contacts or expose injected lines")
    func notificationSenderSafety() {
        for sender in ["Bank13800138000", "138****8000", "*123#", "ABC-12"] {
            #expect(SMSRouting.notificationTitle(sender: sender, contactName: "小杨", region: "上海") == sender)
        }
        #expect(SMSRouting.notificationTitle(sender: "10086\r\n验证码 012345", slotIndex: 0) == "10086 · 卡 1")
        #expect(SMSRouting.notificationTitle(sender: "13800138000", contactName: "👩‍💻小杨\u{2028}卡 1", slotIndex: 1)
                == "👩‍💻小杨 · 卡 2")
        #expect(SMSRouting.notificationTitle(sender: "13800138000", region: "\u{202E}上海\n额外内容", slotIndex: 0)
                == "13800138000 · 上海 · 卡 1")
    }

    @Test("Calls and SMS share a first choice, then restore independent defaults across launches")
    func rememberedLines() throws {
        let suite = "CellBridgeTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var choices = SIMPreferences.load(from: defaults)
        #expect(choices.dialChoice == nil)
        #expect(choices.smsID() == nil)
        choices.select(.call, subID: 42, slot: 2)
        choices.save(to: defaults)
        choices = SIMPreferences.load(from: defaults)
        #expect(choices.dialChoice?.subID == 42)
        #expect(choices.dialChoice?.slot == 2)
        #expect(choices.smsID() == 42)

        choices.select(.sms, subID: 42, slot: 2)
        choices.select(.call, subID: 0, slot: 1)
        choices.save(to: defaults)
        let restored = SIMPreferences.load(from: defaults)
        #expect(restored.dialChoice?.subID == 0)
        #expect(restored.smsID() == 42)
        SIMPreferences().save(to: defaults)
        #expect(SIMPreferences.load(from: defaults) == SIMPreferences())
    }

    @Test("Partial snapshots, removed or moved SIMs never make the displayed slot a routing ID")
    func changingGatewayLines() {
        let first = SMSLine(id: 7, slot: 1, carrier: "A", phoneNumber: nil)
        let second = SMSLine(id: 42, slot: 2, carrier: "B", phoneNumber: nil)
        let replacement = SMSLine(id: 55, slot: 2, carrier: "C", phoneNumber: nil)
        let moved = SMSLine(id: 42, slot: 1, carrier: "B", phoneNumber: nil)
        var choices = SIMPreferences()
        #expect(choices.dialID(lines: [], blocked: []) == nil)
        #expect(choices.dialID(lines: [first, second], blocked: [7]) == 42)
        choices.select(.sms, subID: 42, slot: 2)
        for lines in [[], [first], [first, replacement], [second, first], [moved, replacement]] {
            #expect(choices.dialID(lines: lines, blocked: [42]) == 42)
            #expect(choices.smsID() == 42)
        }
        choices.select(.sms, subID: -1, slot: 1)
        #expect(choices.dialChoice?.subID == 42)
        choices.select(.call, subID: 7, slot: 1)
        #expect(choices.dialID(lines: [first, replacement], blocked: []) == 7)
        #expect(choices.smsID() == 42)
    }

    @Test("Draft and explicit SMS lines take precedence over preferences and thread history")
    func replyLine() {
        var choices = SIMPreferences()
        #expect(choices.smsID(recent: 7) == 7)
        choices.select(.sms, subID: 42, slot: 2)
        #expect(choices.smsID(recent: 7) == 42)
        #expect(choices.smsID(requested: 7, recent: 42) == 7)
        #expect(choices.smsID(draft: 0, requested: 7, recent: 42) == 0)
        choices.select(.sms, subID: 42, slot: nil)
        #expect(choices.dialChoice?.slot == 2)
    }

    @Test("A contact number keeps its international dialing prefix and short codes stay intact")
    func numbers() {
        #expect(SMSRouting.recipient(" 10086\n") == "10086")
        #expect(SMSRouting.recipient("+86 138-0013-8000") == "+8613800138000")
        #expect(SMSRouting.recipient("0086 138 0013 8000") == "008613800138000")
        #expect(SMSRouting.recipient("＋１（４１５）５５５‑０１２３") == "+14155550123")
        #expect(SMSRouting.recipient("+1 (415)\u{202F}555-0123") == "+14155550123")
    }

    @Test("Reject ambiguous, malformed and multi-recipient input", arguments: [
        "", " \n ", "+", "()", "++86", "+0 155", "10+086", "10086 ext 2", "10086;123",
        "10086,10010", "10086\n10010", "10086/10010", "+86 123 +86 456", "*123#",
        "123 (45", "abcdef", "13800138000 13800138001", "+1234567890123456"
    ])
    func invalid(_ input: String) {
        #expect(SMSRouting.recipient(input) == nil)
    }

    @Test("Subscription IDs survive reordering and missing labels")
    func slotOrder() throws {
        let json = """
        [
          {"sub_id":42,"slot_index":1,"carrier_name":" 移动 ","phone_number":" 138****8000 "},
          {"sub_id":7,"slot_index":0,"carrier_name":" ","phone_number":""}
        ]
        """
        let sims = try JSONDecoder().decode([SimCardStatusWire].self, from: Data(json.utf8))
        #expect(SMSRouting.lines(sims) == [
            SMSLine(id: 7, slot: 1, carrier: "卡1", phoneNumber: nil),
            SMSLine(id: 42, slot: 2, carrier: "移动", phoneNumber: "138****8000")
        ])
        let second = try #require(SMSRouting.lines([sims[0]]).first)
        #expect(second.slot == 2)
        #expect(second.slotIndex == 1)
        #expect(second.displayLabel == "SIM2 移动")
    }

    @Test("Missing slot indexes use dialer order and absent subscriptions yield no lines")
    func absentSlots() throws {
        let json = #"[{"sub_id":0},{"sub_id":15},{"sub_id":15},{"sub_id":-1}]"#
        let sims = try JSONDecoder().decode([SimCardStatusWire].self, from: Data(json.utf8))
        let lines = SMSRouting.lines(sims)
        #expect(lines.map(\.id) == [0, 15])
        #expect(lines.map(\.slot) == [1, 2])
        #expect(SMSRouting.lines([]).isEmpty)
    }

    @Test("The picker omits the gateway's network suffix without altering message or routing metadata")
    func cardName() {
        let card = SMSLine(id: 42, slot: 1, carrier: "RedPocket (China Mobile)", phoneNumber: "+12025550123")
        #expect(card.pickerName == "RedPocket")
        #expect(card.displayLabel == "SIM1 RedPocket (China Mobile)")
        #expect(card.id == 42)
        #expect(card.phoneNumber == "+12025550123")
        for (raw, expected) in [
            ("中国电信", "中国电信"),
            ("工作卡 (私人) (China Mobile)", "工作卡 (私人)"),
            ("(工作卡)", "(工作卡)"),
            ("Test (unclosed", "Test (unclosed"),
            ("工作卡 (副卡) 5G", "工作卡 (副卡) 5G")
        ] {
            #expect(SMSLine(id: 7, slot: 2, carrier: raw, phoneNumber: nil).pickerName == expected)
        }
    }
}
