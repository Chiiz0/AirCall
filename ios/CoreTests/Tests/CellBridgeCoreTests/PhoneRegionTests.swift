import Foundation
import Testing
@testable import CellBridgeCore

@Suite("Offline phone regions")
struct PhoneRegionTests {
    @Test func preparedLookupMatchesOfflineLookup() {
        for number in ["13912345678", "+86 139-1234-5678", "01088888888", "+1 415 555 0123", "10086"] {
            let full = PhoneRegion.label(for: number)
            #expect(PhoneRegion.labelIfReady(for: number) == full)
        }
    }

    @Test func mainlandMobileAndLandlineFormats() {
        for number in ["13800138000", "+86 138-0013-8000", "008613800138000", "8613800138000", "１３８００１３"] {
            #expect(PhoneRegion.label(for: number) == "北京")
        }
        #expect(PhoneRegion.label(for: "13912345678") == "江苏 常州")
        #expect(PhoneRegion.label(for: "010-88888888") == "北京")
        #expect(PhoneRegion.label(for: "+86 (21) 5555 0123") == "上海")
        #expect(PhoneRegion.label(for: "0755-8888-8888") == "广东 深圳")
        #expect(PhoneRegion.label(for: "0086 571 1234 5678") == "浙江 杭州")
    }

    @Test func internationalRegionsAndNonGeographicSenders() {
        #expect(PhoneRegion.label(for: "+1 (415) 555-0123") == "美国")
        #expect(PhoneRegion.label(for: "+1 416 555 0123") == "加拿大")
        #expect(PhoneRegion.label(for: "0044 20 7946 0018") == "英国")
        #expect(PhoneRegion.label(for: "+852 2123-4567") == "中国香港")
        #expect(PhoneRegion.label(for: "+853 2812 3456") == "中国澳门")
        #expect(PhoneRegion.label(for: "+886 912 345 678") == "中国台湾")
        for number in ["", "10086", "95588", "4008001234", "106900123456", "138001", "138****8000", "alipay", "X13800138000", "13800138000#1", "+8613800138000123", "++8613800138000", "010-12"] {
            #expect(PhoneRegion.label(for: number) == nil)
        }
    }

    @Test func privateIndexWinsButNeverHidesFallbackForUnknownPrefixes() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        func make(_ city: String, prefix: Int) throws -> RegionIndex {
            let header = try JSONSerialization.data(withJSONObject: [
                "version": "1", "places": ["", city], "areas": [:], "countries": [:], "nanp": [:]
            ])
            var data = Data("ACR1".utf8)
            withUnsafeBytes(of: UInt32(header.count).littleEndian) { data.append(contentsOf: $0) }
            data.append(header)
            data.append(Data(repeating: 0, count: 1_400_000))
            data[8 + header.count + (prefix - 1_300_000) * 2] = 1
            try data.write(to: url)
            return try #require(RegionIndex(url))
        }
        let primary = try make("杭州", prefix: 1_380_013)
        let other = try make("北京", prefix: 1_380_014)
        #expect(PhoneRegion.lookup("13800138000", primary: primary, fallback: other) == "杭州")
        #expect(PhoneRegion.lookup("13800148000", primary: primary, fallback: other) == "北京")
        try Data("ACR1".utf8).write(to: url)
        #expect(RegionIndex(url) == nil)
    }
}
