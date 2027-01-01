@testable import CellBridgeCore
import Foundation
import Testing

@Suite("Call media quality")
struct CallQualityTests {
    @Test("Call stage and gateway transition fields survive protobuf JSON and local storage")
    func phaseWire() throws {
        let data = Data(#"{"type":"call.quality","call_quality":{"call_id":"test","source":"android","phase":"ringing","route_switches":2,"route_switch_max_ms":1217,"tx_write_max_ms":256,"rx_gap_ms":1300,"rx_fill_frames":127,"tx_skipped":158}}"#.utf8)
        let envelope = try JSONDecoder().decode(BridgeEnvelope.self, from: data)
        var row = try #require(envelope.call_quality)
        row.sampled_at_ms = 1_000
        let store = LocalBridgeStore(customPath: ":memory:")
        store.saveCallQuality(row)
        row.sampled_at_ms = 2_000
        row.phase = "unknown-text"
        store.saveCallQuality(row)
        let history = store.callQualityHistory(callID: "test")
        #expect(history.map(\.phase) == ["ringing", nil])
        let summary = CallQualitySummary(samples: history)
        #expect(summary.routeSwitches == 2 && summary.maxSwitchMs == 1_217)
        #expect(summary.maxWriteMs == 256 && summary.maxGapMs == 1_300)
        #expect(summary.fillFrames == 127 && summary.skippedFrames == 158)
        #expect(CallQualityPhase.local(.alerting) == .ringing)
        #expect(CallQualityPhase.local(.active) == .active)
        #expect(CallQualityPhase.local(.dialing) == .dialing)
        #expect(CallQualityPhase.local(.ended) == .ended)
        #expect(CallQualityPhase.local(.unspecified) == nil)
    }

    @Test("Phase filter discards cross-answer window metrics and rebases cumulative counters")
    func phaseSelection() {
        let early = CallQuality(call_id: "a", source: "android", packets_received: 100, packets_lost: 1,
                                buffer_ms: 380, tx_dropped: 158, sampled_at_ms: 1_000, phase: "ringing")
        var first = CallQuality(call_id: "a", source: "android", rtt_ms: 30, packets_received: 210,
                                packets_lost: 3, buffer_ms: 756, tx_dropped: 168, sampled_at_ms: 3_000,
                                phase: "active", route_switches: 1, route_switch_max_ms: 1_200,
                                tx_write_max_ms: 256, rx_gap_ms: 440, rx_fill_frames: 120, tx_skipped: 150)
        let next = CallQuality(call_id: "a", source: "android", rtt_ms: 26, packets_received: 309,
                               packets_lost: 4, buffer_ms: 200, tx_dropped: 171, sampled_at_ms: 5_000,
                               phase: "active", route_switches: 1, route_switch_max_ms: 1_200,
                               tx_write_max_ms: 23, rx_gap_ms: 20, rx_fill_frames: 121, tx_skipped: 150)
        let items = [early, first, next]
        let all = CallQualitySummary(samples: items)
        #expect(all.maxBufferMs == 756 && all.txDropped == 171 && all.maxWriteMs == 256)
        let speech = CallQualitySummary(series: QualitySeries(items, phase: .active))
        #expect(speech.avgBufferMs == 200 && speech.maxBufferMs == 200 && speech.avgRttMs == 28)
        #expect(speech.received == 99 && speech.lost == 1 && speech.lossPct == 1)
        #expect(speech.routeSwitches == 0 && speech.fillFrames == 1 && speech.skippedFrames == 0)
        #expect(speech.maxSwitchMs == nil && speech.maxWriteMs == 23 && speech.maxGapMs == 20)
        #expect(speech.txDropped == 3)
        let short = CallQualitySummary(series: QualitySeries([early, first], phase: .active))
        #expect(short.received == nil && short.avgBufferMs == nil && short.txDropped == nil)
        first.phase = nil
        let legacy = CallQualitySummary(series: QualitySeries([first], phase: .active))
        #expect(legacy.latest == nil)
    }

    @Test("Counter deltas cannot straddle hold, a missing interval or an SSRC switch")
    func heldCall() {
        func sample(_ time: Int64, _ count: Int, phase: String = "active", epoch: Int = 1) -> CallQuality {
            CallQuality(call_id: "call", source: "android", packets_received: count, packets_lost: 0,
                        buffer_ms: 30, dropped: count, stream_epoch: epoch, sampled_at_ms: time, phase: phase)
        }
        let leg = QualitySeries([sample(1, 10), sample(1_000, 20), sample(2_000, 23, phase: "held"),
                                 sample(3_000, 25), sample(4_000, 27), sample(11_000, 100),
                                 sample(12_000, 110, epoch: 2), sample(13_000, 115, epoch: 2)], phase: .active)
        #expect(leg.boundaries == Set([0, 2, 4]))
        let summary = CallQualitySummary(series: leg)
        #expect(summary.received == 17)
        #expect(summary.dropped == 27)
        #expect(summary.lossPct == 0)
    }

    @Test("Late arrivals during a phase cannot inflate its loss or erase loss in a previous stream")
    func lateArrivals() {
        var rows = [CallQuality]()
        for (i, loss) in [0, 2, 4, 1, 2].enumerated() {
            rows.append(CallQuality(call_id: "a", source: "ios", packets_received: i * 10, packets_lost: loss,
                                    stream_epoch: i < 2 ? 1 : 2, sampled_at_ms: Int64(i + 1), phase: "active"))
        }
        let summary = CallQualitySummary(series: QualitySeries(rows, phase: .active))
        #expect(summary.received == 30 && summary.lost == 2)
        #expect(summary.lossPct == 6.25)
    }

    @Test("NetEq target wait and acceleration use window deltas independently of network jitter")
    func targetAndAcceleration() {
        var meter = RTCQualityMeter()
        _ = meter.sample(.init(received: 100, totalSamples: 24_000, emitted: 24_000,
                               targetDelay: 960, removed: 100), callID: "a")
        let next = meter.sample(.init(received: 150, totalSamples: 72_000, emitted: 72_000,
                                      targetDelay: 2_400, removed: 580), callID: "a")
        #expect(next?.buffer_target_ms == 30)
        #expect(next?.accelerated_pct == 1)
        #expect(next?.buffer_ms == nil)
        meter.pause()
        let resumed = meter.sample(.init(received: 200, totalSamples: 120_000, emitted: 120_000,
                                         targetDelay: 3_840, removed: 1_060), callID: "a")
        #expect(resumed?.buffer_target_ms == nil && resumed?.accelerated_pct == nil)
    }

    @Test("Wire decoding distinguishes missing statistics and a measured zero")
    func wire() throws {
        let frame = Data(#"{"type":"call.quality","call_quality":{"call_id":"a","source":"android","remote_rtt_ms":32,"packets_lost":0,"tx_queue_ms":8,"concealment_pct":0.25}}"#.utf8)
        let envelope = try JSONDecoder().decode(BridgeEnvelope.self, from: frame)
        let sample = try #require(envelope.call_quality)
        #expect(sample.rtt_ms == nil)
        #expect(sample.effectiveRttMs == 32)
        #expect(sample.packets_lost == 0)
        #expect(sample.tx_queue_ms == 8)
        #expect(sample.concealment_pct == 0.25)
        #expect(sample.sampled_at_ms == nil)
        #expect(CallQualitySummary(samples: [sample]).lossPct == nil)
        let roundTrip = try JSONDecoder().decode(CallQuality.self, from: JSONEncoder().encode(sample))
        #expect(sample == roundTrip)
    }

    @Test("RTC seconds become milliseconds, cumulative buffer delay and concealment use interval differences")
    func sampling() throws {
        var meter = RTCQualityMeter()
        var reading = RTCQualityMeter.Reading(
            inboundID: "private-rx", outboundID: "private-tx", transport: "host/udp->relay/tcp",
            rtt: 0.0236, remoteRtt: 0.056, jitter: 0.004, received: 97, lost: 3, sent: 100,
            remoteLost: 2, concealed: 960, totalSamples: 96_000, bufferDelay: 2_400, emitted: 96_000
        )
        let initial = meter.sample(reading, callID: "a")
        let first = try #require(initial)
        #expect(first.effectiveRttMs == 24)
        #expect(first.remote_rtt_ms == 56)
        #expect(first.jitter_ms == 4)
        #expect(first.transport == "host/udp->relay/tcp")
        #expect(first.buffer_ms == nil)
        #expect(first.concealment_pct == nil)
        #expect(first.sampled_at_ms == nil)
        let encoded = try JSONEncoder().encode(first)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("private-"))

        reading.rtt = nil
        reading.concealed = 2_880
        reading.totalSamples = 192_000
        reading.bufferDelay = 4_320
        reading.emitted = 192_000
        let next = meter.sample(reading, callID: "a")
        #expect(next?.effectiveRttMs == 56)
        #expect(next?.buffer_ms == 20)
        #expect(next?.concealment_pct == 2)
        let repeated = meter.sample(reading, callID: "a")
        #expect(repeated?.buffer_ms == nil)
        #expect(repeated?.concealment_pct == nil)
    }

    @Test("Pause, missing counters, rollback and stream replacement cannot bridge unrelated sample windows")
    func interruption() {
        var meter = RTCQualityMeter()
        var reading = RTCQualityMeter.Reading(
            inboundID: "one", received: 15, concealed: 10, totalSamples: 100, bufferDelay: 1, emitted: 100
        )
        let first = meter.sample(reading, callID: "a")
        meter.pause()
        reading.totalSamples = 200
        reading.emitted = 200
        let resumed = meter.sample(reading, callID: "a")
        #expect(resumed?.buffer_ms == nil && resumed?.concealment_pct == nil)
        #expect(resumed?.stream_epoch == first?.stream_epoch)
        let onlyRTT = meter.sample(.init(rtt: 0.1), callID: "a")
        #expect(onlyRTT?.stream_epoch == first?.stream_epoch)
        let restored = meter.sample(reading, callID: "a")
        #expect(restored?.stream_epoch == first?.stream_epoch)
        #expect(restored?.concealment_pct == nil)
        reading.received = 1
        reading.emitted = 300
        let reset = meter.sample(reading, callID: "a")
        #expect(reset?.stream_epoch != first?.stream_epoch)
        #expect(reset?.buffer_ms == nil)
        reading.inboundID = "two"
        reading.totalSamples = 400
        reading.jitter = .infinity
        reading.rtt = -1
        let switched = meter.sample(reading, callID: "a")
        #expect(switched?.stream_epoch != reset?.stream_epoch)
        #expect(switched?.jitter_ms == nil && switched?.effectiveRttMs == nil)
        #expect(switched?.concealment_pct == nil)
        let empty = meter.sample(.init(), callID: "a")
        #expect(empty == nil)
    }

    @Test("Per-window inbound and RTCP loss use the correct denominators")
    func loss() {
        let first = CallQuality(call_id: "a", source: "ios", packets_received: 99, packets_lost: 1,
                                packets_sent: 100, remote_lost: 2)
        var next = CallQuality(call_id: "a", source: "ios", packets_received: 197, packets_lost: 3,
                               packets_sent: 200, remote_lost: 5)
        #expect(next.lossPct(since: first) == 2)
        #expect(next.remoteLossPct(since: first) == 3)
        #expect(first.lossPct(since: first) == nil)
        #expect(first.remoteLossPct(since: next) == nil)
        next.packets_received = 99
        #expect(next.lossPct(since: first) == 100)
        next.packets_lost = -1
        #expect(next.lossPct(since: first) == nil)
        next.outbound_epoch = 2
        #expect(next.remoteLossPct(since: first) == nil)
        next.outbound_epoch = nil
        next.source = "android"
        #expect(next.remoteLossPct(since: first) == nil)
        next.source = "ios"
        next.call_id = "b"
        #expect(next.remoteLossPct(since: first) == nil)
    }

    @Test("Summary weights loss by packets, handles late packets, independent counter resets and new epochs")
    func summary() {
        let first = CallQuality(call_id: "a", source: "ios", rtt_ms: 40, jitter_ms: 4, packets_received: 93,
                                packets_lost: 7, packets_sent: 100, remote_lost: 5, stream_epoch: 1, outbound_epoch: 1)
        let later = CallQuality(call_id: "a", source: "ios", rtt_ms: 60, jitter_ms: 0, packets_received: 195,
                                packets_lost: 5, packets_sent: 200, remote_lost: 6, buffer_ms: 20,
                                concealment_pct: 0.5, stream_epoch: 1, outbound_epoch: 1)
        let restarted = CallQuality(call_id: "a", source: "ios", packets_received: 98, packets_lost: 2,
                                    packets_sent: 250, remote_lost: 10, stream_epoch: 1, outbound_epoch: 1)
        let replacement = CallQuality(call_id: "a", source: "ios", packets_received: 198, packets_lost: 2,
                                      packets_sent: 250, remote_lost: 15, stream_epoch: 2, outbound_epoch: 2)
        let summary = CallQualitySummary(samples: [first, later, restarted, replacement, replacement])
        #expect(summary.received == 491 && summary.lost == 9)
        #expect(summary.lossPct == 1.8)
        #expect(summary.sent == 500 && summary.remoteLost == 25)
        #expect(summary.remoteLossPct == 5)
        #expect(summary.avgRttMs == 50 && summary.maxRttMs == 60)
        #expect(summary.avgJitterMs == 2 && summary.maxJitterMs == 4)
        #expect(summary.avgBufferMs == 20 && summary.avgConcealmentPct == 0.5)
        #expect(summary.latest == replacement)
        #expect(CallQualitySummary(samples: []).avgRttMs == nil)
    }

    @Test("Independent SSRC changes and temporary gaps cannot duplicate the opposite direction or queue counters")
    func independentDirections() throws {
        var meter = RTCQualityMeter()
        var reading = RTCQualityMeter.Reading(outboundID: "local", sent: 10, remoteLost: 0)
        let initial = meter.sample(reading, callID: "a")
        var first = try #require(initial)
        first.dropped = 3
        reading.inboundID = "peer"
        reading.received = 99
        reading.lost = 1
        reading.sent = 110
        let secondSample = meter.sample(reading, callID: "a")
        var second = try #require(secondSample)
        second.tx_dropped = 8
        #expect(first.outbound_epoch == second.outbound_epoch)
        #expect(first.stream_epoch == second.stream_epoch)
        meter.pause()
        reading.inboundID = "new-peer"
        reading.received = 198
        reading.lost = 2
        reading.sent = 210
        reading.remoteLost = 2
        let nextSample = meter.sample(reading, callID: "a")
        var third = try #require(nextSample)
        third.tx_dropped = 9
        third.write_errors = 2
        #expect(third.lossPct(since: second) == nil)
        #expect(third.remoteLossPct(since: second) == 2)
        reading.outboundID = "new-local"
        reading.sent = 300
        reading.remoteLost = 3
        reading.received = 297
        reading.lost = 3
        let finalSample = meter.sample(reading, callID: "a")
        var fourth = try #require(finalSample)
        fourth.dropped = 4
        fourth.write_errors = 3
        #expect(fourth.lossPct(since: third) == 1)
        #expect(fourth.remoteLossPct(since: third) == nil)
        let summary = CallQualitySummary(samples: [first, second, third, fourth])
        #expect(summary.received == 396 && summary.lost == 4)
        #expect(summary.sent == 510 && summary.remoteLost == 5)
        #expect(summary.dropped == 4 && summary.txDropped == 9 && summary.writeErrors == 3)
    }

    @Test("No fabricated loss for relay counters or partial reports")
    func missingLoss() {
        let relay = CallQuality(call_id: "a", source: "relay_android", transport: "tcp", packets_received: 100,
                                packets_sent: 98, queue_ms: 4, dropped: 2, write_errors: 0, rx_errors: 1)
        let next = CallQuality(call_id: "a", source: "relay_android", packets_received: 200, packets_sent: 198)
        let summary = CallQualitySummary(samples: [relay, next])
        #expect(summary.received == 200 && summary.sent == 198)
        #expect(summary.dropped == 2 && summary.txDropped == nil)
        #expect(summary.writeErrors == 0 && summary.rxErrors == 1)
        #expect(summary.lossPct == nil && summary.remoteLossPct == nil)
        let first = CallQuality(call_id: "a", source: "android", packets_received: 98, packets_lost: 2)
        let partial = CallQuality(call_id: "a", source: "android", packets_received: 198)
        #expect(CallQualitySummary(samples: [first, partial]).lossPct == 2)
    }

    @Test("SQLite history retains four sources, deduplicates updates and supports inclusive incremental reads")
    func history() {
        let store = LocalBridgeStore(customPath: ":memory:")
        for source in ["ios", "android", "relay_ios", "relay_android"] {
            let sample = CallQuality(call_id: "a", source: source, rtt_ms: 20, sampled_at_ms: 20)
            store.saveCallQuality(sample)
            store.saveCallQuality(sample)
        }
        store.saveCallQuality(.init(call_id: "a", source: "ios", transport: "host/udp->203.0.113.9", sampled_at_ms: 10))
        store.saveCallQuality(.init(call_id: "a", source: "unknown", sampled_at_ms: 30))
        store.saveCallQuality(.init(call_id: "b", source: "android", sampled_at_ms: 40))
        let rows = store.callQualityHistory(callID: "a")
        #expect(rows.count == 5)
        #expect(rows.first?.sampled_at_ms == 10 && rows.first?.transport == nil)
        #expect(store.callQualityHistory(callID: "a", since: 20).count == 4)
        #expect(store.callQualityHistory(callID: "a", since: 21).isEmpty)
        #expect(store.callQualityHistory(callID: "b").count == 1)
        store.clearAllLocalData()
        #expect(store.callQualityHistory(callID: "a").isEmpty)
        #expect(store.callQualityHistory(callID: "b").isEmpty)
    }

    @Test("SQLite bounds orphan samples and removes history when the corresponding call log ages out")
    func retention() {
        let store = LocalBridgeStore(customPath: ":memory:")
        for timestamp: Int64 in 1...5 {
            store.saveCallQuality(.init(call_id: "a", source: "ios", sampled_at_ms: timestamp), maxRows: 3)
        }
        #expect(store.callQualityHistory(callID: "a").compactMap(\.sampled_at_ms) == [3, 4, 5])
        store.saveCallQuality(.init(call_id: "b", source: "android", sampled_at_ms: 6))
        store.upsertCallLogs([.init(call_id: "a", started_at_ms: 10), .init(call_id: "b", started_at_ms: 20)], maxRows: 1)
        #expect(store.callQualityHistory(callID: "a").isEmpty)
        #expect(store.callQualityHistory(callID: "b").count == 1)
    }

    @Test("History survives reopening, honors last-write-wins and drops non-protocol transport text")
    func persistedHistory() {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let path = directory.appendingPathComponent("quality.sqlite").path
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let store = LocalBridgeStore(customPath: path)
            store.saveCallQuality(.init(call_id: "a", source: "ios", rtt_ms: 21, sampled_at_ms: 100))
            store.saveCallQuality(.init(call_id: "a", source: "ios", transport: "device:opaque",
                                        rtt_ms: 18, sampled_at_ms: 100))
            store.saveCallQuality(.init(call_id: "a", source: "relay_ios", transport: "tcp",
                                        queue_ms: 0, sampled_at_ms: 100))
            store.saveCallQuality(.init(call_id: "a", source: "android", sampled_at_ms: nil))
        }
        let reopened = LocalBridgeStore(customPath: path)
        let rows = reopened.callQualityHistory(callID: "a")
        #expect(rows.count == 2)
        #expect(rows.first?.rtt_ms == 18 && rows.first?.transport == nil)
        #expect(rows.last?.transport == "tcp" && rows.last?.queue_ms == 0)
    }
}
