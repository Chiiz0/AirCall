@testable import CellBridgeCore
import Foundation
import Testing

@Suite("Egress IP hints")
struct EgressIPTests {
    let endpoints = ["aircall.ezcnet.com:9443", "aircall.infinimesh.cloud:8443"]

    @Test("The visitor location wins over ASN and registration, even with reversed relay order")
    func mainland() throws {
        let json = #"{"ip":"192.0.2.2","location":{"country_code":"cn"},"registry":{"country_code":"US"}}"#
        let ip = try EgressIP.parse(Data(json.utf8))
        #expect(ip.address == "192.0.2.2")
        #expect(ip.countryName == "中国大陆")
        #expect(ip.suggestedRegion(for: endpoints) == .domestic)
        #expect(ip.suggestedRegion(for: [endpoints[0]]) == nil)
    }

    @Test("International exits support IPv6 and never suggest an unconfigured route",
          arguments: ["HK", "MO", "TW", "SG", "US", "MY"])
    func international(_ code: String) throws {
        let json = #"{"ip":"2001:db8::1","location":{"country_code":"\#(code)"}}"#
        let ip = try EgressIP.parse(Data(json.utf8))
        #expect(ip.address == "2001:db8::1")
        #expect(ip.countryName != nil)
        #expect(ip.suggestedRegion(for: endpoints) == .international)
        #expect(ip.suggestedRegion(for: ["custom.example", endpoints[1]]) == nil)
    }

    @Test("No guess for invalid or missing locations", arguments: [
        #"{"ip":"192.0.2.1","location":null,"registry":{"country_code":"CN"}}"#,
        #"{"ip":"192.0.2.1","location":{"country_code":"ZZ"}}"#,
        #"{"ip":"192.0.2.1","location":{"country_code":"invalid"}}"#
    ])
    func unknown(_ json: String) throws {
        let ip = try EgressIP.parse(Data(json.utf8))
        #expect(ip.suggestedRegion(for: endpoints) == nil)
    }

    @Test("Reject non-IP responses", arguments: ["<html>", "{}", #"{"ip":"example.com"}"#,
        #"{"ip":"2001:db8::1%en0"}"#, #"{"ip":"192.0.2.1\u0000.example"}"#])
    func invalid(_ json: String) {
        #expect(throws: (any Error).self) { try EgressIP.parse(Data(json.utf8)) }
    }
}
