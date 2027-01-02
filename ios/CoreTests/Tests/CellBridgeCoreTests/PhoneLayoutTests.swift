@testable import CellBridgeCore
import Foundation
import Testing

@Suite("Adaptive phone layout")
struct PhoneLayoutTests {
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
