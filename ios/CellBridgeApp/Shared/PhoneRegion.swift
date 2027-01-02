import Foundation
import os

/// Geographic numbering areas, never a subscriber's live location. Both the
/// containing app and the notification extension can look up a number offline.
enum PhoneRegion {
    private struct Indexes: Sendable {
        let gateway: RegionIndex?
        let bundled: RegionIndex?
    }

    // Accessing a lazy static while another thread loads it can block. Publish
    // only complete, immutable indexes through a separate, memory-only path.
    private static let ready = OSAllocatedUnfairLock<Indexes?>(initialState: nil)
    private static let loaded: Indexes = {
        let indexes = Indexes(gateway: gateway, bundled: bundled)
        ready.withLock { $0 = indexes }
        return indexes
    }()

    static func prewarm() {
        DispatchQueue.global(qos: .userInitiated).async { _ = loaded }
    }

    static func labelIfReady(for number: String) -> String? {
        guard let indexes = ready.withLockIfAvailable({ $0 }) ?? nil else { return nil }
        return lookup(number, primary: indexes.gateway, fallback: indexes.bundled)
    }

    private static let bundled: RegionIndex? = {
        #if SWIFT_PACKAGE
        let resources = Bundle.module
        #else
        let resources = Bundle.main
        #endif
        return resources.url(forResource: "PhoneRegions", withExtension: "idx").flatMap(RegionIndex.init)
    }()
    private static let gateway: RegionIndex? = {
        #if os(iOS)
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: SharedKeychain.appGroupIdentifier
        ) else { return nil }
        return RegionIndex(container.appendingPathComponent("Library/OnePlusRegions.idx"))
        #else
        return nil
        #endif
    }()

    static func label(for number: String) -> String? {
        lookup(number, primary: loaded.gateway, fallback: loaded.bundled)
    }

    static func lookup(_ raw: String, primary: RegionIndex?, fallback: RegionIndex?) -> String? {
        guard raw.utf8.count <= 100 else { return nil }
        // Accept formatted numbers, but never turn an alphanumeric SMS sender,
        // masked contact, service code or an extension into somebody else's number.
        var digits = ""
        var international = false
        for c in raw.folding(options: .widthInsensitive, locale: nil) {
            if c == "+", digits.isEmpty, !international { international = true }
            else if c.isASCII && c.isNumber { digits.append(c) }
            else if !c.isWhitespace && !"()-‐‑–.".contains(c) { return nil }
        }
        if !international && digits.hasPrefix("00") {
            international = true
            digits.removeFirst(2)
        }
        guard (7...15).contains(digits.count) else { return nil }
        if international {
            guard !digits.hasPrefix("0") else { return nil }
            guard digits.hasPrefix("86") else { return fallback?.international(digits) }
            digits.removeFirst(2)
        } else if digits.hasPrefix("861"), digits.count == 13 {
            digits.removeFirst(2)
        }

        if (7...11).contains(digits.count), let prefix = Int(digits.prefix(7)), (1_300_000..<2_000_000).contains(prefix) {
            return primary?.mobile(prefix) ?? fallback?.mobile(prefix)
        }

        // Local landlines require a trunk prefix. In international form +86
        // replaces it. Do not mistake 106 service senders for Beijing landlines.
        if digits.first == "0" { digits.removeFirst() }
        else if !international { return nil }
        guard (9...11).contains(digits.count) else { return nil }
        let area = String(digits.prefix(digits.hasPrefix("10") || digits.first == "2" ? 2 : 3))
        guard (7...8).contains(digits.count - area.count) else { return nil }
        return primary?.areas[area] ?? fallback?.areas[area]
    }
}

struct RegionIndex: Sendable {
    private struct Metadata: Decodable {
        let version: String
        let places: [String]
        let areas: [String: String]
        let countries: [String: String]
        let nanp: [String: String]
    }

    private let info: Metadata
    private let bytes: Data
    private let offset: Int
    var areas: [String: String] { info.areas }
    var version: String { info.version }

    init?(_ url: URL) {
        // A private device sync may replace the file. Use an immutable copy so
        // a partial update cannot invalidate a mapping in the running extension.
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1_400_008...1_600_000).contains(size),
              let data = try? Data(contentsOf: url), data.count == size,
              data.prefix(4) == Data("ACR1".utf8) else { return nil }
        let length = data[4..<8].reversed().reduce(0) { ($0 << 8) + Int($1) }
        guard length + 8 + 1_400_000 == size,
              let metadata = try? JSONDecoder().decode(Metadata.self, from: data[8..<(8 + length)]),
              metadata.places.first == "", !metadata.version.isEmpty else { return nil }
        info = metadata
        bytes = data
        offset = 8 + length
    }

    func mobile(_ prefix: Int) -> String? {
        guard (1_300_000..<2_000_000).contains(prefix) else { return nil }
        let i = offset + 2 * (prefix - 1_300_000)
        let id = Int(bytes[i]) | (Int(bytes[i + 1]) << 8)
        guard id > 0 && id < info.places.count else { return nil }
        return info.places[id]
    }

    func international(_ digits: String) -> String? {
        if digits.first == "1" {
            guard digits.count == 11 else { return nil }
            guard let iso = info.nanp[String(digits.dropFirst().prefix(3))] else { return "北美" }
            return Self.country(iso)
        }
        if digits.first == "7" {
            guard digits.count == 11 else { return nil }
            return digits.hasPrefix("76") || digits.hasPrefix("77") ? "哈萨克斯坦" : "俄罗斯"
        }
        for length in 1...3 {
            let prefix = String(digits.prefix(length))
            guard let iso = info.countries[prefix] else { continue }
            switch iso {
            case "HK": return digits.count == 11 ? "中国香港" : nil
            case "MO": return digits.count == 11 ? "中国澳门" : nil
            case "TW": return (11...12).contains(digits.count) ? "中国台湾" : nil
            default: return digits.count - length >= 6 ? Self.country(iso) : nil
            }
        }
        return nil
    }

    private static func country(_ iso: String) -> String? {
        Locale(identifier: "zh_Hans_CN").localizedString(forRegionCode: iso)
    }
}
