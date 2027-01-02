import Foundation

/// Presentation only. The system phone handle always keeps the original number.
struct CallerIdentity {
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

    /// CallKit and LiveCommunicationKit expose a single display name. The OS
    /// decides whether to honor the line break on each presentation surface.
    var systemDisplayName: String {
        let firstLine = name.map { number.isEmpty ? $0 : "\($0) · \(number)" } ?? number
        guard let region, !firstLine.isEmpty else { return firstLine }
        return "\(firstLine)\n\(region)"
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
