@testable import CellBridgeCore
import Foundation
import Testing

@Suite("SMS addressing and line selection")
struct SMSRoutingTests {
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
