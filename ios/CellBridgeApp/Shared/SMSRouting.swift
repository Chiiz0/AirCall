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

/// Retain the exact choice while the contact card and (on compact phones)
/// the recents sheet dismiss. A replacement SIM in that slot is not the same line.
struct ContactGatewayAction {
    let purpose: SIMPreferences.Purpose
    let number: String
    let line: SMSLine

    init?(_ purpose: SIMPreferences.Purpose, number: String, line: SMSLine) {
        guard let number = SMSRouting.recipient(number), line.id >= 0 else { return nil }
        self.purpose = purpose
        self.number = number
        self.line = line
    }

    func isAvailable(in sims: [SimCardStatusWire]) -> Bool {
        SMSRouting.lines(sims).contains { $0.id == line.id && $0.slot == line.slot }
            && sims.first { $0.sub_id == line.id }?.in_service == true
    }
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

    func lastUsedID(for purpose: Purpose) -> Int32? {
        (purpose == .call ? call : sms)?.subID
    }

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
    /// The notification body and OTP stay separate from the lock-screen title.
    /// Pass only a confirmed, zero-based Android slot index.
    static func notificationTitle(
        sender: String, contactName: String? = nil, region: String? = nil,
        slotIndex: Int32? = nil, isFlash: Bool = false
    ) -> String {
        // Alphanumeric service IDs and masked numbers can share digits with a
        // contact. Keep their original spelling and avoid matching by digits.
        let number = recipient(sender)
        let name = number == nil ? nil : titleLine(contactName)
        let address = titleLine(sender)
        let fallback = address?.lowercased() == "unknown" ? nil : address
        var parts = [name ?? fallback ?? "未知发件人"]
        if name == nil, let number, number.filter(\.isNumber).count >= 7, let place = titleLine(region) {
            parts.append(place)
        }
        if let slotIndex, (0...1).contains(slotIndex) {
            parts.append("卡 \(slotIndex + 1)")
        }
        if isFlash { parts.append("闪信") }
        return parts.joined(separator: " · ")
    }

    private static func titleLine(_ value: String?) -> String? {
        guard let value else { return nil }
        // Drop injected lines and explicit text-direction changes while keeping
        // formatting in phone numbers and emoji sequences in contact names.
        let first = value.trimmingCharacters(in: .whitespacesAndNewlines).prefix { !$0.isNewline }
        let safe = first.unicodeScalars.filter { !$0.properties.isBidiControl && $0.properties.generalCategory != .control }
        let line = String(String.UnicodeScalarView(safe)).trimmingCharacters(in: .whitespaces)
        return line.isEmpty ? nil : line
    }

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
