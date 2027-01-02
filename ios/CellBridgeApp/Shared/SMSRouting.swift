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
