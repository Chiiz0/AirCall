@testable import CellBridgeCore
import Foundation
import Testing

@Suite("Call shield display and editing")
struct CallShieldPresentationTests {
    private func sims() throws -> [SimCardStatusWire] {
        let data = #"[{"sub_id":12,"slot_index":1,"carrier_name":"中国电信"},{"sub_id":7,"carrier_name":"RedPocket (China Mobile)"}]"#
        return try JSONDecoder().decode([SimCardStatusWire].self, from: Data(data.utf8))
    }

    @Test("Sparse ProtoJSON keeps disabled rules and midnight when another field is edited")
    func sparse() throws {
        let raw = #"{"enabled":true,"sim_rules":[{"quiet_hours_enabled":true,"quiet_end_minute":495},{"slot_index":1,"enabled":true}]}"#
        var policy = try JSONDecoder().decode(CallShieldPolicyWire.self, from: Data(raw.utf8))
        let line = ShieldLine(slot: 0, sims: try sims())
        #expect(line.name == "RedPocket")
        line.update(&policy) { $0.block_international = true }
        let edited = policy.rule(forSlot: 0)
        #expect(edited.sub_id == 7)
        #expect(edited.enabled != true)
        #expect(edited.block_marketing != true)
        #expect(edited.block_international == true)
        #expect(SimShieldRuleWire.minute(SimShieldRuleWire.time(edited.quiet_start_minute)) == 0)
        #expect(edited.quiet_end_minute == 495)
        #expect(policy.rule(forSlot: 1).enabled == true)
        #expect(policy.rule(forSlot: 1).block_international != true)
        #expect(policy.cloud_lookup_enabled != true)
    }

    @Test("A subscription keeps its own rule after the two SIMs change slots")
    func swapped() throws {
        var policy = CallShieldPolicyWire(sim_rules: [
            .init(slot_index: 0, sub_id: 12, block_strangers: true),
            .init(slot_index: 1, sub_id: 7, block_all_incoming: true)
        ])
        let line = ShieldLine(slot: 1, sims: try sims())
        #expect(line.rule(in: policy).block_strangers == true)
        line.update(&policy) { $0.block_strangers = false }
        #expect(policy.rule(forSlot: 0).block_strangers == false)
        #expect(policy.rule(forSlot: 1).sub_id == 7)
        #expect(policy.rule(forSlot: 1).block_all_incoming == true)
        #expect(policy.enabled == false)
    }

    @Test("History uses the recorded slot, then the subscription, then a SIM label")
    func history() throws {
        let sims = try sims()
        var call = CallLogEntryWire(call_id: "sample", sub_id: 12, slot_index: 0, sim_label: "SIM1 Work (Roaming)")
        #expect(call.historySlot(in: sims) == 0)
        #expect(call.historyCarrier(in: sims) == "Work")
        call.slot_index = nil
        #expect(call.historySlot(in: sims) == 1)
        call.sub_id = nil
        call.sim_label = "SIM2 Work"
        #expect(call.historySlot(in: []) == 1)
        call.sim_label = "SIM1 O2"
        #expect(call.historySlot(in: []) == 0)
    }

    @Test("Invalid or private callers cannot be dialed or messaged")
    func hidden() {
        for value in ["-1", "-2", "private", "未知号码", "123,456", ""] {
            #expect(CallLogEntryWire(call_id: "a", remote_number: value).callableNumber == nil)
        }
        #expect(CallLogEntryWire(call_id: "b", remote_number: "+1 (202) 555-0100").callableNumber == "+12025550100")
    }

    @Test("Quiet hours preserve minutes across midnight and time zones")
    func clock() {
        for minute: Int32 in [0, 1, 495, 1380, 1439] {
            #expect(SimShieldRuleWire.minute(SimShieldRuleWire.time(minute)) == minute)
        }
    }

    @Test("List matching handles duplicates and never joins two numbers")
    func numbers() {
        let policy = CallShieldPolicyWire(whitelist_numbers: ["95555", "13800006600"],
                                          blacklist_numbers: ["4008009999"], blocked_prefixes: ["952"])
        #expect(ShieldNumberKind.allow.contains("95555", in: policy))
        #expect(ShieldNumberKind.allow.contains("+86 138-0000-6600", in: policy))
        #expect(!ShieldNumberKind.block.contains("95555", in: policy))
        #expect(ShieldNumberKind.block.contains("4008009999", in: policy))
        #expect(ShieldNumberKind.allow.parse("123,456") == nil)
        #expect(ShieldNumberKind.prefix.parse(" ９５２* ") == "952")
        #expect(ShieldNumberKind.prefix.parse("+852") == "+852")
        for invalid in ["+", "*", "952**", "95*2", "1,2", "9+52"] {
            #expect(ShieldNumberKind.prefix.parse(invalid) == nil)
        }
    }

    @Test("Carrier digits do not override the live call's SIM number")
    func liveLabel() throws {
        let line = CallLineDisplay(subID: 7, label: "SIM2", sims: try sims())
        #expect(line.slotNumber == 1)
        #expect(line.carrierName == "RedPocket")
        let fallback = CallLineDisplay(subID: 0, label: "SIM1 O2 (Roaming)", sims: [])
        #expect(fallback.slotNumber == 1)
        #expect(fallback.carrierName == "O2")
        #expect(!fallback.isVoLTE)
    }
}
