@testable import CellBridgeCore
import Foundation
import Testing

@Suite("Adaptive phone layout")
struct PhoneLayoutTests {
    @Test("Contact cards never use foreign suffixes or name-only mappings as record identifiers")
    func contactCardIdentity() {
        let resolver = ContactResolver()
        resolver.registerCustomMappings(["+86 139 1234 5678": "林夏"])
        resolver.registerCustomMappings(["+44 139 1234 5678": "Aster"])
        #expect(resolver.displayName(for: "13912345678") == "林夏")
        #expect(resolver.displayName(for: "0086 139 1234 5678") == "林夏")
        #expect(resolver.displayName(for: "+4413912345678") == "Aster")
        #expect(resolver.displayName(for: "+4913912345678") == nil)
        #expect(resolver.displayName(for: "004913912345678") == nil)
        #expect(resolver.contactIdentifiers(for: "13912345678").isEmpty)
    }

    @Test("Adding a phone avoids duplicate mainland numbers without matching arbitrary suffixes")
    func contactPhoneMatches() {
        let number = "13912345678"
        for value in ["139 1234 5678", "+86 139-1234-5678", "008613912345678", "8613912345678"] {
            #expect(PhoneNumberDisplay.matchesForContact(value, number))
            #expect(PhoneNumberDisplay.matchesForContact(number, value))
        }
        #expect(PhoneNumberDisplay.matchesForContact("+1 (415) 555-0123", "+14155550123"))
        #expect(PhoneNumberDisplay.matchesForContact("95555", "95555"))
        for other in ["+4413912345678", "13912345679", "139****5678", "13912345678,123", ""] {
            #expect(!PhoneNumberDisplay.matchesForContact(number, other))
        }
    }

    @Test("The first system line includes the city while the in-app region stays complete")
    func callerAndRegion() {
        let number = "139 1234 5678"
        let initial = CallerIdentity(number: number, name: nil)
        #expect(initial.systemDisplayName == number)
        let caller = CallerIdentity(number: number, name: "+86 13912345678", region: PhoneRegion.label(for: number))
        #expect(caller.title == number)
        #expect(caller.name == nil)
        #expect(caller.region == "江苏 常州")
        #expect(caller.systemDisplayName == "139 1234 5678 · 常州")
    }

    @Test("Contact names cannot displace the region or add extra lines")
    func callerContact() {
        let caller = CallerIdentity(number: "02155550103", name: " 林夏\r\n公司 ", region: " 上海\n")
        #expect(caller.title == "林夏 公司")
        #expect(caller.systemDisplayName == "林夏 公司 · 02155550103 · 上海")
        let service = CallerIdentity(number: "10086", name: " \n", region: PhoneRegion.label(for: "10086"))
        #expect(service.region == nil)
        #expect(service.systemDisplayName == "10086")
        #expect(CallerIdentity(number: "10086", name: "客服", region: "  ").systemDisplayName == "客服 · 10086")
    }

    @Test("No fabricated city for shared area codes, long names or international callers")
    func compactRegion() {
        for (region, place) in [("陕西 西安", "西安"), ("四川 成都/眉山/资阳", "四川"),
                                ("云南 大理白族自治州", "云南"), ("内蒙古 呼和浩特", "呼和浩特"),
                                ("美国", "美国"), ("中国香港", "中国香港")] {
            let caller = CallerIdentity(number: "1234567", name: nil, region: region)
            #expect(caller.systemDisplayName == "1234567 · \(place)")
            #expect(caller.region == region)
        }
    }

    @Test("Both PushKit and WebSocket delivery orders preserve the best known caller")
    func mergingCaller() {
        let number = "13912345678"
        let named = CallerIdentity(number: number, name: "林夏")
        let located = CallerIdentity(number: number, name: nil, region: "江苏 常州")
        let complete = named.merging(located)
        #expect(complete == located.merging(named))
        #expect(complete.systemDisplayName == "林夏 · 13912345678 · 常州")
        #expect(complete.merging(CallerIdentity(number: "+86 13912345678", name: nil)) == complete)
        #expect(complete.merging(CallerIdentity(number: "02155550103", name: "其他", region: "上海")) == complete)
        for text in ["加密来电", "未知号码", ""] {
            let pending = CallerIdentity(number: text, name: nil)
            #expect(complete.merging(pending) == complete)
            #expect(pending.merging(complete) == complete)
        }
    }

    @Test("The call button moves clear of the tab bar in short landscape panes")
    func shortLandscape() {
        let pane = CGSize(width: 667, height: 240)
        let grid = KeypadMetrics(size: pane, accessibility: false, simCount: 2)
        #expect(grid.actionsByNumber)
        #expect(4 * grid.keySize + 3 * grid.rowSpacing + 16 <= pane.height)
        #expect(3 * grid.keySize + 2 * grid.columnSpacing <= grid.headerWidth)
    }

    @Test("Fit keys to their own pane when the system rearranges the display")
    func dialPad() {
        for size in [CGSize(width: 375, height: 530), CGSize(width: 422, height: 625),
                     CGSize(width: 669, height: 380), CGSize(width: 440, height: 235),
                     CGSize(width: 240, height: 510)] {
            let grid = KeypadMetrics(size: size, accessibility: false, simCount: 2)
            let available = grid.wide ? size.width - grid.headerWidth - 16 : size.width
            #expect(grid.keySize >= 44)
            #expect(3 * grid.keySize + 2 * grid.columnSpacing <= available)
            #expect(grid.stackSIMs == (grid.headerWidth < 260))
            #expect(KeypadMetrics(size: size, accessibility: true, simCount: 2).stackSIMs)
        }
    }

    @Test("Call keypad leaves room for the fixed end button")
    func inCallPad() {
        for size in [CGSize(width: 310, height: 330), CGSize(width: 400, height: 606),
                     CGSize(width: 660, height: 430)] {
            let grid = InCallGridMetrics(size: size, keypad: true, ringing: false, captionHeight: 20)
            #expect(grid.diameter >= 44)
            #expect(grid.columnWidth * 3 <= size.width)
            #expect(4 * grid.diameter + 3 * grid.gap + grid.footerSpace <= size.height)
        }
    }
}
