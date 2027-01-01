@testable import CellBridgeCore
import Testing

@Suite("WebSocket node routing")
struct NodeConnectionPlanTests {
    let primary = "wss://a.example.net/ws?role=ios&format=json"
    let secondary = "wss://b.example.net/ws?role=ios&format=json"

    @Test("A pinned node always connects directly, including cold start, handoff and backoff")
    func direct() {
        for selection in [SharedKeychain.NodeSelection.primary, .secondary] {
            let addresses = SharedKeychain.resolvedWSSURLs(primary: primary, secondary: secondary, selection: selection)
            let chosen = selection == .primary ? primary : secondary
            let other = selection == .primary ? secondary : primary
            for active in [nil, other, chosen] {
                for retry in [0, 1, 2, 64] {
                    #expect(NodeConnectionPlan(endpoints: addresses, active: active, retry: retry) == .direct(chosen))
                }
            }
        }
    }

    @Test("Automatic mode compares two nodes but gives a live ICE session a reconnect window")
    func automatic() {
        let both = SharedKeychain.resolvedWSSURLs(primary: primary, secondary: secondary, selection: .automatic)
        #expect(NodeConnectionPlan(endpoints: both, active: nil, retry: 0) == .compare(both))
        #expect(NodeConnectionPlan(endpoints: both, active: secondary, retry: 1) == .direct(secondary))
        #expect(NodeConnectionPlan(endpoints: both, active: secondary, retry: 2) == .compare(both))
        #expect(NodeConnectionPlan(endpoints: [primary], active: nil, retry: 0) == .direct(primary))
        #expect(NodeConnectionPlan(endpoints: [], active: primary, retry: 0) == .unconfigured)
    }
}
