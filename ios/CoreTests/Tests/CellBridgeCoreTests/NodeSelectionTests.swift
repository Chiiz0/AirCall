@testable import CellBridgeCore
import Testing

@Suite("Gateway node preferences")
struct NodeSelectionTests {
    typealias Selection = SharedKeychain.NodeSelection
    let primary = "wss://main.example:8443/proxy/ws?role=ios&format=json&tag=a%2Fb"
    let secondary = "ws://other.example:9443/bridge?role=ios&format=json"

    @Test("Existing installs default to automatic and every saved mode round-trips")
    func storedSelection() {
        #expect(Selection(storedValue: nil) == .automatic)
        #expect(Selection(storedValue: "unknown") == .automatic)
        for mode in Selection.allCases {
            #expect(Selection(storedValue: mode.rawValue) == mode)
        }
    }

    @Test("Pinning limits routing to one endpoint without changing its scheme, path or query")
    func pinning() {
        #expect(SharedKeychain.resolvedWSSURLs(primary: primary, secondary: secondary, selection: .automatic) == [primary, secondary])
        #expect(SharedKeychain.resolvedWSSURLs(primary: primary, secondary: secondary, selection: .primary) == [primary])
        #expect(SharedKeychain.resolvedWSSURLs(primary: primary, secondary: secondary, selection: .secondary) == [secondary])
        #expect(SharedKeychain.resolvedWSSURLs(primary: "", secondary: secondary, selection: .primary).isEmpty)
    }

    @Test("Removing or duplicating the alternate keeps routing manual")
    func missingSecondary() {
        #expect(Selection.secondary.available(hasSecondary: false) == .primary)
        for missing in ["", "  ", "not a host", "https://MAIN.example:8443", "wss://main.example:8443/ws"] {
            #expect(SharedKeychain.resolvedWSSURLs(primary: primary, secondary: missing, selection: .secondary) == [primary])
        }
    }

    @Test("Saving a compact settings form preserves unchanged full URLs")
    func editingHostFields() {
        for endpoint in [primary, secondary] {
            let field = SharedKeychain.compactHostPort(endpoint)
            #expect(SharedKeychain.endpointForHostInput(field, stored: endpoint) == endpoint)
        }
        #expect(SharedKeychain.endpointForHostInput("", stored: secondary).isEmpty)
        #expect(SharedKeychain.endpointForHostInput("new.example:9443", stored: primary) == "wss://new.example:9443/ws?role=ios&format=json")
        #expect(SharedKeychain.endpointForHostInput("wss://ws.example", stored: primary) == "wss://ws.example/ws?role=ios&format=json")
    }

    @Test("Partial updates retain local addresses and a new gateway drops the old alternate")
    func provisioning() {
        let credentials = SharedKeychain.provisionedEndpoints(.init(jwt: "new"), primary: primary, secondary: secondary)
        #expect(credentials.primary == primary)
        #expect(credentials.secondary == secondary)
        let changed = SharedKeychain.provisionedEndpoints(.init(wssURL: "new.example:8443"), primary: primary, secondary: secondary)
        #expect(changed.secondary.isEmpty)
        #expect(SharedKeychain.resolvedWSSURLs(primary: changed.primary, secondary: changed.secondary, selection: .secondary)
            == ["wss://new.example:8443/ws?role=ios&format=json"])
        let paired = SharedKeychain.provisionedEndpoints(
            .init(wssURL: "new.example:8443", altWSSURL: "alt.example:9443"), primary: primary, secondary: secondary
        )
        #expect(SharedKeychain.resolvedWSSURLs(primary: paired.primary, secondary: paired.secondary, selection: .secondary)
            == ["wss://alt.example:9443/ws?role=ios&format=json"])
    }
}
