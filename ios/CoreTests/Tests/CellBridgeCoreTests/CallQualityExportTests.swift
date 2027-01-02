@testable import CellBridgeCore
import Foundation
import Testing

@Suite("Single-call quality export")
struct CallQualityExportTests {
    @Test("The trace is the first 12 bytes of SHA-256 over the original UTF-8 call ID")
    func traceVectors() throws {
        // These strings have the same human-readable form but different UTF-8 bytes.
        for (id, expected) in [
            ("abc", "ba7816bf8f01cfea414140de"),
            ("ABCDEF01-2345-6789-ABCD-EF0123456789", "5c56c744211d5bac25c31355"),
            ("A\u{e9}测试", "bc7fc1578121e65dd0291073"),
            ("Ae\u{301}测试", "58346ae67462013a7fdc8cb1")
        ] {
            let archive = CallQualityExport(callID: id, samples: [])
            #expect(archive.trace == expected)
            let document = try decode(archive)
            #expect(document["trace"] as? String == expected)
            #expect((document["samples"] as? [Any])?.isEmpty == true)
        }
    }

    @Test("Export revalidates untrusted text, exact call identity, source and timestamp")
    func privacy() throws {
        let id = "A\u{e9}测试"
        let samples = [
            CallQuality(call_id: id, source: "android", transport: "host/udp->203.0.113.9",
                        tx_dropped: 0, sampled_at_ms: 12, phase: "token=secret"),
            CallQuality(call_id: id, source: "ios", transport: "relay/udp\r\na=ice-pwd:password",
                        rtt_ms: 0, sampled_at_ms: 13, phase: "active"),
            CallQuality(call_id: id, source: "device-private", sampled_at_ms: 14),
            CallQuality(call_id: id, source: "ios", sampled_at_ms: 0),
            CallQuality(call_id: id, source: "ios"),
            CallQuality(call_id: "Ae\u{301}测试", source: "ios", rtt_ms: 321, sampled_at_ms: 15),
            CallQuality(call_id: "another-call", source: "android", rtt_ms: 300, sampled_at_ms: 16)
        ]
        let document = try decode(.init(callID: id, samples: samples))
        #expect(Set(document.keys) == ["trace", "samples"])
        let rows = try #require(document["samples"] as? [[String: Any]])
        try #require(rows.count == 2)
        #expect(Set(rows[0].keys) == ["sampled_at_ms", "source", "tx_dropped"])
        #expect(Set(rows[1].keys) == ["sampled_at_ms", "source", "rtt_ms", "phase"])
        #expect(rows[0]["source"] as? String == "android")
        #expect(rows[1]["phase"] as? String == "active")
    }

    @Test("A reopened history exports all four sources, including simultaneous samples and original counters")
    func completeStoredSamples() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("quality.sqlite").path
        let id = "AirCall-01"
        let time: Int64 = 1_798_882_086_553
        let samples = [
            CallQuality(call_id: id, source: "ios", transport: "host/udp->relay/udp", rtt_ms: 51,
                        jitter_ms: 2, packets_received: 14, packets_lost: -1, packets_sent: 15,
                        remote_lost: 0, buffer_ms: 80, concealment_pct: 0.5, remote_rtt_ms: 18,
                        stream_epoch: 1, outbound_epoch: 2, sampled_at_ms: time, phase: "ringing",
                        buffer_target_ms: 24, accelerated_pct: 1.25),
            CallQuality(call_id: id, source: "android", queue_ms: 0, dropped: 1, write_errors: 0,
                        tx_queue_ms: 3, tx_dropped: 0, rx_errors: 2, sampled_at_ms: time + 1, phase: "active",
                        route_switches: 2, route_switch_max_ms: 91, tx_write_max_ms: 12,
                        rx_gap_ms: 113, rx_fill_frames: 11, tx_skipped: 18),
            CallQuality(call_id: id, source: "relay_android", transport: "udp", sampled_at_ms: time + 1),
            CallQuality(call_id: id, source: "relay_ios", transport: "tcp", sampled_at_ms: time + 1)
        ]
        do {
            let store = LocalBridgeStore(customPath: path)
            for sample in samples.reversed() { store.saveCallQuality(sample) }
            store.saveCallQuality(.init(call_id: "other", source: "ios", sampled_at_ms: time))
            store.upsertCallLogs([.init(call_id: id, remote_number: "private-number", started_at_ms: .init(time))])
        }
        let history = LocalBridgeStore(customPath: path).callQualityHistory(callID: id)
        let archive = CallQualityExport(callID: id, samples: history)
        let document = try decode(archive)
        #expect(document["trace"] as? String == "46e569a604273f659a869d8f")
        let rows = try #require(document["samples"] as? [[String: Any]])
        #expect(rows.count == samples.count)
        for (sample, row) in zip(samples, rows) {
            let original = try JSONEncoder().encode(sample)
            var expected = try #require(JSONSerialization.jsonObject(with: original) as? [String: Any])
            expected.removeValue(forKey: "call_id")
            #expect(NSDictionary(dictionary: row).isEqual(to: expected))
        }
    }

    private func decode(_ archive: CallQualityExport) throws -> [String: Any] {
        let data = try JSONEncoder().encode(archive)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
