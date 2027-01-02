import Foundation

/// Display only. Leave service IDs, masked senders and other countries intact.
/// Continue to use the original handle for matching, copying, dialing and SMS.
enum PhoneNumberDisplay {
    static func grouped(_ raw: String) -> String {
        guard let match = raw.wholeMatch(of: #/(\+86|0086|86)?(1[3-9][0-9])([0-9]{4})([0-9]{4})/#) else {
            return raw
        }
        let (_, country, prefix, middle, last) = match.output
        let mobile = "\(prefix) \(middle) \(last)"
        return country.map { "\($0) \(mobile)" } ?? mobile
    }

    /// Compare complete numbers only. Contact lookup's suffix matching would
    /// incorrectly merge numbers with distinct international calling codes.
    static func matchesForContact(_ stored: String, _ incoming: String) -> Bool {
        guard let lhs = SMSRouting.recipient(stored), let rhs = SMSRouting.recipient(incoming) else { return false }
        if lhs == rhs { return true }
        func mobile(_ value: String) -> Substring? {
            value.wholeMatch(of: #/(?:\+86|0086|86)?(1[3-9][0-9]{9})/#)?.output.1
        }
        guard let left = mobile(lhs) else { return false }
        return left == mobile(rhs)
    }
}

/// A saved name replaces both the number and region in recent calls and SMS.
/// Keep the formatted number available for the contact menu.
struct PhonePeerDisplay {
    let name: String?
    let number: String
    let region: String?
    var title: String { name ?? number }

    init(_ raw: String, name: String?) {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = trimmed?.isEmpty == false ? trimmed : nil
        self.number = PhoneNumberDisplay.grouped(raw)
        self.region = self.name == nil ? PhoneRegion.label(for: raw) : nil
    }
}

/// Presentation only. The system phone handle always keeps the original number.
struct CallerIdentity: Equatable {
    let number: String
    let name: String?
    let region: String?

    init(number: String, name: String?, region: String? = nil) {
        let number = Self.singleLine(number)
        self.number = number
        self.name = name.map(Self.singleLine).flatMap { candidate in
            guard !candidate.isEmpty, candidate != number else { return nil }
            if candidate.allSatisfy({ $0.isNumber || "+-() ".contains($0) }),
               PhoneNumberNormalizer.normalize(candidate) == PhoneNumberNormalizer.normalize(number) {
                return nil
            }
            return candidate
        }
        self.region = region.map(Self.singleLine).flatMap { $0.isEmpty ? nil : $0 }
    }

    var title: String { name ?? number }

    /// A snapshot or encrypted push may carry only a placeholder. Enrich the
    /// same call without ever replacing one known number with a different one.
    func merging(_ incoming: CallerIdentity) -> CallerIdentity {
        if incoming.number.isEmpty || incoming.number == "未知号码" || incoming.number == "加密来电" { return self }
        if number.isEmpty || number == "未知号码" || number == "加密来电" { return incoming }
        guard PhoneNumberNormalizer.normalize(number) == PhoneNumberNormalizer.normalize(incoming.number) else {
            return self
        }
        return CallerIdentity(number: number, name: name ?? incoming.name, region: region ?? incoming.region)
    }

    /// The lock screen can clip the display name at the first newline.
    /// Keep the complete region for our own views and only shorten it here.
    var systemDisplayName: String {
        let caller = name.map { number.isEmpty ? $0 : "\($0) · \(number)" } ?? number
        guard let region, !caller.isEmpty else { return caller }
        let parts = region.split(separator: " ", maxSplits: 1)
        // A shared area code does not identify one of its cities. A long
        // prefecture name also fits better as the province on compact banners.
        let place = parts.count == 2
            ? String(parts[1].contains("/") || parts[1].count > 4 ? parts[0] : parts[1])
            : region
        return "\(caller) · \(place)"
    }

    private static func singleLine(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// All sizes are local to a keypad pane, after the system bars and any split.
struct KeypadMetrics {
    let wide: Bool
    let headerWidth: CGFloat
    let stackSIMs: Bool
    let actionsByNumber: Bool
    let keySize: CGFloat
    let rowSpacing: CGFloat
    let columnSpacing: CGFloat

    init(size: CGSize, accessibility: Bool, simCount: Int) {
        wide = size.width >= 440 && size.height < 480
        headerWidth = wide ? min(390, size.width * 0.5) : size.width
        stackSIMs = accessibility || headerWidth < 260 || simCount > 2
        // In short landscape windows move the actions below the number so
        // the bottom tab bar never covers a fifth row of controls.
        actionsByNumber = wide && size.height < 290
        let width = wide ? size.width - headerWidth - 16 : size.width
        let height = size.height - (wide ? 16 : stackSIMs ? 260 : 210)
        let rows: CGFloat = actionsByNumber ? 4 : 5
        rowSpacing = min(17, max(5, floor(height * 0.027)))
        let heightLimit = (height - (rows - 1) * rowSpacing) / rows
        let widthLimit = (width - 48) / 3
        // Very small panes can scroll. Preserve the minimum hit target.
        keySize = min(88, max(44, floor(min(widthLimit, heightLimit))))
        columnSpacing = min(28, max(8, floor((width - 3 * keySize) / 4)))
    }
}

/// Keep the answer/end row outside the scrollable grid even at large type sizes.
struct InCallGridMetrics {
    let columnWidth: CGFloat
    let diameter: CGFloat
    let gap: CGFloat
    let footerSpace: CGFloat

    init(size: CGSize, keypad: Bool, ringing: Bool, captionHeight: CGFloat) {
        columnWidth = max(44, min(118, floor((size.width - 16) / 3)))
        gap = min(keypad ? 12 : 18, max(4, floor(size.height * (keypad ? 0.024 : 0.045))))
        let rows: CGFloat = keypad ? 5 : 3
        let labels: CGFloat = keypad ? 0 : 2 * (captionHeight + 6)
        let rowHeight: CGFloat = (size.height - gap * (rows + 1) - labels) / rows
        diameter = max(44, min(82, columnWidth - 12, floor(rowHeight)))
        footerSpace = diameter + gap * 3 + (ringing ? captionHeight + 6 : 0)
    }
}
