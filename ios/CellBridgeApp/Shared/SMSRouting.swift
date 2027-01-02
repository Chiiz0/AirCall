import Foundation

struct SMSLine: Identifiable, Hashable, Sendable {
    let id: Int32 // Android subscription ID, independent of the displayed slot.
    let slot: Int
    let carrier: String
    let phoneNumber: String?

    var slotIndex: Int32 { Int32(slot - 1) }
    var displayLabel: String { "SIM\(slot) \(carrier)" }

    var pickerName: String { SimCardStatusWire.compactCarrierName(carrier) }
}

/// Store only Android subscription IDs and a last-known slot for the dialer's
/// loading state. A slot is never a substitute for a missing subscription.
struct SIMPreferences: Codable, Equatable {
    enum Purpose { case call, sms }
    struct Choice: Codable, Equatable {
        let subID: Int32
        let slot: Int?
    }

    private static let key = "com.cellbridge.simPreferences"
    private var call: Choice?
    private var sms: Choice?

    var dialChoice: Choice? { call ?? sms }

    mutating func select(_ purpose: Purpose, subID: Int32, slot: Int?) {
        guard subID >= 0 else { return }
        let known = [call, sms].compactMap { $0 }.first { $0.subID == subID }
        let choice = Choice(subID: subID, slot: slot ?? known?.slot)
        switch purpose {
        case .call: call = choice
        case .sms: sms = choice
        }
    }

    /// A partial gateway snapshot must not reroute a saved choice to another line.
    func dialID(lines: [SMSLine], blocked: Set<Int32>) -> Int32? {
        dialChoice?.subID ?? lines.first { !blocked.contains($0.id) }?.id ?? lines.first?.id
    }

    func smsID(draft: Int32? = nil, requested: Int32? = nil, recent: Int32? = nil) -> Int32? {
        draft ?? requested ?? sms?.subID ?? call?.subID ?? recent
    }

    static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: key),
              let value = try? JSONDecoder().decode(Self.self, from: data),
              (value.call?.subID ?? 0) >= 0, (value.sms?.subID ?? 0) >= 0 else { return Self() }
        return value
    }

    func save(to defaults: UserDefaults = .standard) {
        if call == nil && sms == nil {
            defaults.removeObject(forKey: Self.key)
        } else if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.key)
        }
    }
}

enum SMSRouting {
    /// Validate a single address before removing formatting. Filtering for digits
    /// alone can append an extension or a second pasted recipient to the number.
    static func recipient(_ raw: String) -> String? {
        let input = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: .widthInsensitive, locale: nil)
        // Contacts uses typographic hyphens and narrow spaces. Exclude line breaks,
        // comma pauses and semicolon waits even when surrounded by valid digits.
        let number = #/
            \+? \p{Zs}*
            (?: [0-9] | \( [0-9]+ \) )
            (?: [\p{Zs}.\-\u{2010}\u{2011}]* (?: [0-9] | \( [0-9]+ \) ) )*
            /#
        guard input.wholeMatch(of: number) != nil else { return nil }
        // Keep the dialing prefix intact. PhoneNumberNormalizer is for matching threads.
        let digits = input.filter(\.isNumber)
        if input.hasPrefix("+") {
            guard !digits.hasPrefix("0"), (2...15).contains(digits.count) else { return nil }
            return "+" + digits
        }
        return digits.count <= 20 ? digits : nil
    }

    static func lines(_ sims: [SimCardStatusWire]) -> [SMSLine] {
        var seen: Set<Int32> = []
        return sims.enumerated().compactMap { index, sim -> SMSLine? in
            guard sim.sub_id >= 0, seen.insert(sim.sub_id).inserted else { return nil }
            let slot = (sim.slot_index.flatMap { $0 >= 0 ? Int($0) : nil } ?? index) + 1
            let carrier = sim.carrier_name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let number = sim.phone_number?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return SMSLine(id: sim.sub_id, slot: slot, carrier: carrier.isEmpty ? "卡\(slot)" : carrier,
                           phoneNumber: number.isEmpty ? nil : number)
        }.sorted { $0.slot < $1.slot }
    }
}
