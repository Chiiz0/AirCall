@testable import CellBridgeCore
import Testing

@Suite("Gateway region labels")
struct NodeRegionTests {
    let domestic = "wss://aircall.infinimesh.cloud:8443/ws?role=ios&format=json"
    let international = "wss://aircall.ezcnet.com:9443/ws?role=ios&format=json"

    @Test("Only the documented hosts and addresses have a default region")
    func exactHosts() {
        for endpoint in [domestic, "AIRCALL.INFINIMESH.CLOUD:8443", "118.31.119.174", "https://118.31.119.174:443"] {
            #expect(SharedKeychain.localNodeRegion(for: endpoint, verified: [:]) == .domestic)
        }
        for endpoint in [international, "aircall.ezcnet.com", "47.57.245.116:9443"] {
            #expect(SharedKeychain.localNodeRegion(for: endpoint, verified: [:]) == .international)
        }
        for unknown in [
            "", "global.example", "sg.example", "example.cn", "aircall.infinimesh.cloud.example",
            "extra.aircall.ezcnet.com", "wss://self.example/ws?target=aircall.ezcnet.com"
        ] {
            #expect(SharedKeychain.localNodeRegion(for: unknown, verified: [:]) == nil)
        }
        #expect(SharedKeychain.nodeTitle(for: "wss://self.example:9443/ws?role=ios") == "self.example:9443")
    }

    @Test("Reported region wins over node ID and domain, auto can use a recognized ID")
    func healthMarkers() {
        #expect(SharedKeychain.nodeRegion(for: domestic, nodeRegion: " GLOBAL ", nodeID: "cn") == .international)
        #expect(SharedKeychain.nodeRegion(for: international, nodeRegion: "auto", nodeID: "CN") == .domestic)
        #expect(SharedKeychain.nodeRegion(for: "self.example", nodeRegion: "auto", nodeID: "primary") == nil)
        #expect(SharedKeychain.formatRegionalNodeSummary(
            nodeID: "global", nodeRegion: "auto", hostPort: "self.example:9443", rttMs: 19
        ) == "国际节点 · self.example:9443 (19ms)")
    }

    @Test("A verified origin survives a changed URL path and query, without affecting another port")
    func verifiedOrigins() {
        let verified = ["https://aircall.ezcnet.com:9443": "domestic", "https://self.example:8443": "international"]
        #expect(SharedKeychain.localNodeRegion(for: international, verified: verified) == .domestic)
        #expect(SharedKeychain.localNodeRegion(for: "wss://SELF.example:8443/other?role=ios", verified: verified) == .international)
        #expect(SharedKeychain.localNodeRegion(for: "self.example:9443", verified: verified) == nil)
    }

    @Test("Joining via the international relay does not assume a domestic first slot or add endpoints")
    func internationalFirst() {
        let single = SharedKeychain.provisionedEndpoints(.init(wssURL: international), primary: "", secondary: "")
        #expect(single.primary == international)
        #expect(single.secondary.isEmpty)
        let pair = SharedKeychain.provisionedEndpoints(
            .init(wssURL: international, altWSSURL: domestic), primary: "", secondary: ""
        )
        #expect(SharedKeychain.resolvedWSSURLs(primary: pair.primary, secondary: pair.secondary, selection: .automatic)
            == [international, domestic])
        #expect(SharedKeychain.resolvedWSSURLs(primary: pair.primary, secondary: pair.secondary, selection: .secondary)
            == [domestic])
    }

    @Test("Refreshing the same two relays in reverse order preserves fixed destinations and new URL queries")
    func reverseRefresh() {
        let updated = SharedKeychain.provisionedEndpoints(
            .init(wssURL: international + "&v=2", altWSSURL: domestic + "&v=2"),
            primary: domestic, secondary: international
        )
        #expect(updated.primary == domestic + "&v=2")
        #expect(updated.secondary == international + "&v=2")
    }
}
