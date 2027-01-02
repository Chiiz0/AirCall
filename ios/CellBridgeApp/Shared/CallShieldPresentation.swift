import Foundation

/// The relay resolves a matching subscription before falling back to its slot.
struct ShieldLine: Identifiable {
    let id: Int32
    let subID: Int32?
    let name: String

    init(slot: Int32, sims: [SimCardStatusWire]) {
        id = slot
        let sim = sims.first { ($0.slot_index ?? 0) == slot }
        subID = sim?.sub_id
        let carrier = sim?.carrier_name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        name = carrier.isEmpty ? "卡\(slot + 1)" : SimCardStatusWire.compactCarrierName(carrier)
    }

    func rule(in policy: CallShieldPolicyWire) -> SimShieldRuleWire {
        if let subID, subID > 0, let match = policy.sim_rules?.first(where: { $0.sub_id == subID }) {
            return match
        }
        return policy.rule(forSlot: id)
    }

    func update(_ policy: inout CallShieldPolicyWire, change: (inout SimShieldRuleWire) -> Void) {
        let slot = rule(in: policy).slot_index ?? 0
        policy.updateRule(forSlot: slot) { rule in
            if let subID, subID > 0 { rule.sub_id = subID }
            change(&rule)
        }
    }
}

/// Live calls use their current subscription. A historic record keeps its original label.
struct CallLineDisplay {
    let slotNumber: Int
    let carrierName: String
    let isVoLTE: Bool

    static func slot(from label: String?) -> Int32 {
        label?.split(whereSeparator: \.isWhitespace).first == "SIM2" ? 1 : 0
    }

    init(subID: Int32, label: String, sims: [SimCardStatusWire]) {
        let sim = sims.first { $0.sub_id == subID }
        let slot = sim.map { $0.slot_index ?? 0 } ?? Self.slot(from: label)
        slotNumber = Int(slot) + 1
        let name = sim?.carrier_name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let fallback = label.split(whereSeparator: \.isWhitespace)
        let stored = fallback.first == "SIM\(slotNumber)" ? fallback.dropFirst().joined(separator: " ") : label
        let carrier = name.isEmpty ? stored : name
        carrierName = carrier.isEmpty ? "卡\(slotNumber)" : SimCardStatusWire.compactCarrierName(carrier)
        isVoLTE = sim?.volte_registered == true
    }
}

extension CallLogEntryWire {
    var callableNumber: String? {
        guard let remote_number else { return nil }
        return SMSRouting.recipient(remote_number)
    }

    func historySlot(in sims: [SimCardStatusWire]) -> Int32 {
        if let slot_index, slot_index >= 0 { return slot_index }
        if let sub_id, sub_id > 0, let sim = sims.first(where: { $0.sub_id == sub_id }) {
            return sim.slot_index ?? 0
        }
        // A missing slot is normally proto3's zero. Older records can retain just "SIM2 …".
        return CallLineDisplay.slot(from: sim_label)
    }

    func historyCarrier(in sims: [SimCardStatusWire]) -> String {
        let slot = historySlot(in: sims)
        let label = sim_label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tag = "SIM\(slot + 1)"
        if label.hasPrefix(tag + " ") {
            return SimCardStatusWire.compactCarrierName(String(label.dropFirst(tag.count + 1)))
        }
        return ShieldLine(slot: slot, sims: sims).name
    }
}

extension SimShieldRuleWire {
    // ProtoJSON omits midnight (zero). New policies already have explicit defaults.
    static func time(_ minute: Int32?) -> Date {
        Date(timeIntervalSinceReferenceDate: Double(min(1439, max(0, minute ?? 0))) * 60)
    }

    static func minute(_ time: Date) -> Int32 {
        let parts = Calendar(identifier: .gregorian).dateComponents(in: .gmt, from: time)
        return Int32((parts.hour ?? 0) * 60 + (parts.minute ?? 0))
    }
}

enum ShieldNumberKind: String, CaseIterable, Identifiable {
    case allow = "白名单"
    case block = "黑名单"
    case prefix = "拦截号段"

    var id: Self { self }

    func entries(in policy: CallShieldPolicyWire) -> [String] {
        switch self {
        case .allow: policy.whitelist_numbers ?? []
        case .block: policy.blacklist_numbers ?? []
        case .prefix: policy.blocked_prefixes ?? []
        }
    }

    func parse(_ raw: String) -> String? {
        guard self == .prefix else { return SMSRouting.recipient(raw) }
        var input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: .widthInsensitive, locale: nil)
        if input.hasSuffix("*") { input.removeLast() }
        guard input.wholeMatch(of: #/\+?[0-9]{1,20}/#) != nil else { return nil }
        return input
    }

    func contains(_ value: String, in policy: CallShieldPolicyWire) -> Bool {
        let entries = entries(in: policy)
        if self == .prefix { return entries.contains { parse($0) == value } }
        let keys = Set(PhoneNumberNormalizer.matchKeys(for: value))
        return entries.contains { !keys.isDisjoint(with: PhoneNumberNormalizer.matchKeys(for: $0)) }
    }
}
