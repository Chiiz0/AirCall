@testable import CellBridgeCore
import Foundation
import Testing

@Suite("SIM signal presentation")
struct SIMSignalTests {
    private func decode(_ fields: String) throws -> SimCardStatusWire {
        try JSONDecoder().decode(SimCardStatusWire.self, from: Data(fields.utf8))
    }

    @Test("Use the gateway's calibrated level independently of the carrier or dBm")
    func calibratedLevel() throws {
        let sim = try decode(#"{"in_service":true,"signal_level":3,"signal_dbm":-99,"network_type":"5G NR"}"#)
        #expect(sim.signal == .bars(3))
        #expect(sim.measuredDBm == -99)
        #expect(try decode(#"{"in_service":true,"signal_level":1,"signal_dbm":-99}"#).signal == .bars(1))
    }

    @Test("Omitted proto3 defaults cannot turn stale readings into a live signal")
    func noService() throws {
        for fields in [
            #"{"signal_level":4,"signal_dbm":-75}"#,
            #"{"in_service":false,"signal_level":3,"signal_dbm":-99}"#
        ] {
            let sim = try decode(fields)
            #expect(sim.signal == .noService)
            #expect(sim.measuredDBm == nil)
        }
    }

    @Test("A measured zero stays zero, absent or invalid samples stay unknown")
    func zeroAndUnknown() throws {
        #expect(try decode(#"{"in_service":true,"signal_dbm":-135}"#).signal == .bars(0))
        #expect(try decode(#"{"in_service":true,"signal_level":0}"#).signal == .bars(0))
        #expect(try decode(#"{"in_service":true}"#).signal == .unknown)
        #expect(try decode(#"{"in_service":true,"signal_level":5}"#).signal == .unknown)
        #expect(try decode(#"{"in_service":true,"signal_dbm":2147483647}"#).signal == .unknown)
    }
}
