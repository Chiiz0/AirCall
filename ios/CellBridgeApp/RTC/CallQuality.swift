import CryptoKit
import Foundation

enum CallQualityPhase: String, CaseIterable, Sendable {
    case dialing, ringing, active, held, ended

    static func local(_ state: CallStateWire) -> Self? {
        switch state {
        case .dialing: .dialing
        case .alerting, .iosRinging, .parkingForIOS, .answering: .ringing
        case .active: .active
        case .holding: .held
        case .ended: .ended
        case .idle, .unspecified: nil
        }
    }
}

/// One observation of one direction. The iPhone supplies the arrival time locally.
public struct CallQuality: Codable, Equatable, Sendable {
    static let sources: Set<String> = ["ios", "ios_audio", "android", "relay_ios", "relay_android"]

    public var call_id: String
    public var source: String
    public var transport: String?
    public var rtt_ms: Int?
    public var jitter_ms: Int?
    public var packets_received: Int?
    public var packets_lost: Int?
    public var packets_sent: Int?
    public var remote_lost: Int?
    public var buffer_ms: Int?
    public var concealment_pct: Double?
    public var queue_ms: Int?
    public var dropped: Int?
    public var write_errors: Int?
    public var tx_queue_ms: Int?
    public var tx_dropped: Int?
    public var rx_errors: Int?
    public var remote_rtt_ms: Int?
    public var stream_epoch: Int?
    public var outbound_epoch: Int?
    public var sampled_at_ms: Int64?
    public var phase: String?
    public var route_switches: Int?
    public var route_switch_max_ms: Int?
    public var tx_write_max_ms: Int?
    public var rx_gap_ms: Int?
    public var rx_fill_frames: Int?
    public var tx_skipped: Int?
    // Local NetEq observations. Target and actual wait can differ during catch-up.
    public var buffer_target_ms: Int?
    public var accelerated_pct: Double?
    // Local sampling and capture clocks. No track IDs, device names, audio or levels.
    public var stats_report_ms: Int64?
    public var stats_at_ms: Int64?
    public var stats_window_ms: Int?
    public var main_delay_ms: Int?
    public var capture_ms: Int?
    public var capture_muted: Bool?
    // Actual hardware and software-clock counters, mono samples at 48 kHz.
    public var mic_samples: Int?
    public var mic_fill_samples: Int?
    public var mic_discard_samples: Int?
    public var mic_gap_ms: Int?
    public var speaker_gap_ms: Int?
    public var speaker_compressed_samples: Int?
    public var speaker_discard_samples: Int?
    public var speaker_starved_samples: Int?
    public var speaker_queue_peak_samples: Int?
    public var audio_tick_gap_ms: Int?
    public var audio_io_errors: Int?
    public var audio_io_restarts: Int?
    public var audio_io_status: Int?
    // Separate event rows keep route transitions out of RTP delta calculations.
    public var route_at_ms: Int64?
    public var route_event: Int?
    public var route_reason: Int?
    public var speaker_requested: Bool?
    public var speaker_active: Bool?
    public var sample_rate_hz: Int?
    public var io_buffer_us: Int?
    public var input_channels: Int?
    public var output_channels: Int?
    public var route_apply_ms: Int?

    mutating func stampReceipt(nowMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)) {
        // Locally stamped samples can queue together behind UI work. Preserve the
        // callback instant and the serial event keys, even on the same main-loop turn.
        if source == "ios_audio", sampled_at_ms != nil { return }
        sampled_at_ms = source == "ios" ? stats_at_ms ?? nowMs : nowMs
    }

    public var effectiveRttMs: Int? { counter(rtt_ms) ?? counter(remote_rtt_ms) }

    public func lossPct(since previous: CallQuality) -> Double? {
        loss(since: previous, sent: false)
    }

    public func remoteLossPct(since previous: CallQuality) -> Double? {
        loss(since: previous, sent: true)
    }

    private func loss(since previous: CallQuality, sent: Bool) -> Double? {
        guard call_id == previous.call_id, source == previous.source,
              (sent ? outbound_epoch == previous.outbound_epoch : stream_epoch == previous.stream_epoch),
              let count = counter(sent ? packets_sent : packets_received),
              let before = counter(sent ? previous.packets_sent : previous.packets_received),
              let lost = counter(sent ? remote_lost : packets_lost),
              let lostBefore = counter(sent ? previous.remote_lost : previous.packets_lost),
              count >= before, lost >= lostBefore else { return nil }
        return packetLoss(count: count - before, lost: lost - lostBefore, sent: sent)
    }

    // Do not persist addresses, candidate IDs or arbitrary text from the signaling channel.
    static func safeTransport(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty, raw.utf8.count <= 48 else { return nil }
        let value = raw.lowercased()
        let endpoints = value.components(separatedBy: "->")
        guard endpoints.count <= 2 else { return nil }
        for endpoint in endpoints {
            let parts = endpoint.components(separatedBy: "/")
            guard parts.last == "udp" || parts.last == "tcp" || parts.last == "unknown" else { return nil }
            if parts.count == 1 { continue }
            guard parts.count == 2, ["host", "srflx", "prflx", "relay", "unknown"].contains(parts[0]) else { return nil }
        }
        return value
    }
}

/// A single call's unfiltered history. Only the explicitly listed fields can
/// leave the app, even if new identifiers are added to the wire model later.
struct CallQualityExport: Encodable, Sendable {
    private let callID: String
    private let samples: [CallQuality]
    let trace: String

    init(callID: String, samples: [CallQuality]) {
        self.callID = callID
        self.samples = samples
        // Match the gateway and relay byte-for-byte, including case and Unicode.
        trace = SHA256.hash(data: Data(callID.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private enum DocumentKey: CodingKey { case trace, samples }
    private enum SampleKey: CodingKey {
        case sampled_at_ms, source, phase, transport, rtt_ms, remote_rtt_ms, jitter_ms
        case packets_received, packets_lost, packets_sent, remote_lost, stream_epoch, outbound_epoch
        case buffer_ms, buffer_target_ms, concealment_pct, accelerated_pct, queue_ms, tx_queue_ms
        case dropped, tx_dropped, write_errors, rx_errors, route_switches, route_switch_max_ms
        case tx_write_max_ms, rx_gap_ms, rx_fill_frames, tx_skipped
        case mic_samples, mic_fill_samples, mic_discard_samples
        case mic_gap_ms, speaker_gap_ms, speaker_compressed_samples
        case speaker_discard_samples, speaker_starved_samples, speaker_queue_peak_samples
        case audio_tick_gap_ms, audio_io_errors, audio_io_restarts
        case audio_io_status
        case stats_report_ms, stats_at_ms, stats_window_ms, main_delay_ms, capture_ms, capture_muted
        case route_at_ms, route_event, route_reason, speaker_requested, speaker_active, sample_rate_hz
        case io_buffer_us, input_channels, output_channels, route_apply_ms
    }

    func encode(to encoder: Encoder) throws {
        var document = encoder.container(keyedBy: DocumentKey.self)
        try document.encode(trace, forKey: .trace)
        var list = document.nestedUnkeyedContainer(forKey: .samples)
        for s in samples {
            guard !callID.isEmpty, s.call_id.utf8.elementsEqual(callID.utf8),
                  CallQuality.sources.contains(s.source), let ms = s.sampled_at_ms, ms > 0 else { continue }
            var row = list.nestedContainer(keyedBy: SampleKey.self)
            try row.encode(ms, forKey: .sampled_at_ms)
            try row.encode(s.source, forKey: .source)
            try row.encodeIfPresent(s.phase.flatMap(CallQualityPhase.init(rawValue:))?.rawValue, forKey: .phase)
            if s.source == "ios_audio" {
                try row.encodeIfPresent(s.route_at_ms, forKey: .route_at_ms)
                try row.encodeIfPresent(s.route_event, forKey: .route_event)
                try row.encodeIfPresent(s.route_reason, forKey: .route_reason)
                try row.encodeIfPresent(s.speaker_requested, forKey: .speaker_requested)
                try row.encodeIfPresent(s.speaker_active, forKey: .speaker_active)
                try row.encodeIfPresent(s.sample_rate_hz, forKey: .sample_rate_hz)
                try row.encodeIfPresent(s.io_buffer_us, forKey: .io_buffer_us)
                try row.encodeIfPresent(s.input_channels, forKey: .input_channels)
                try row.encodeIfPresent(s.output_channels, forKey: .output_channels)
                try row.encodeIfPresent(s.route_apply_ms, forKey: .route_apply_ms)
                continue
            }
            if s.source == "ios" {
                try row.encodeIfPresent(s.stats_report_ms, forKey: .stats_report_ms)
                try row.encodeIfPresent(s.stats_at_ms, forKey: .stats_at_ms)
                try row.encodeIfPresent(s.stats_window_ms, forKey: .stats_window_ms)
                try row.encodeIfPresent(s.main_delay_ms, forKey: .main_delay_ms)
                try row.encodeIfPresent(s.capture_ms, forKey: .capture_ms)
                try row.encodeIfPresent(s.capture_muted, forKey: .capture_muted)
                try row.encodeIfPresent(s.mic_samples, forKey: .mic_samples)
                try row.encodeIfPresent(s.mic_fill_samples, forKey: .mic_fill_samples)
                try row.encodeIfPresent(s.mic_discard_samples, forKey: .mic_discard_samples)
                try row.encodeIfPresent(s.mic_gap_ms, forKey: .mic_gap_ms)
                try row.encodeIfPresent(s.speaker_gap_ms, forKey: .speaker_gap_ms)
                try row.encodeIfPresent(s.speaker_compressed_samples, forKey: .speaker_compressed_samples)
                try row.encodeIfPresent(s.speaker_discard_samples, forKey: .speaker_discard_samples)
                try row.encodeIfPresent(s.speaker_starved_samples, forKey: .speaker_starved_samples)
                try row.encodeIfPresent(s.speaker_queue_peak_samples, forKey: .speaker_queue_peak_samples)
                try row.encodeIfPresent(s.audio_tick_gap_ms, forKey: .audio_tick_gap_ms)
                try row.encodeIfPresent(s.audio_io_errors, forKey: .audio_io_errors)
                try row.encodeIfPresent(s.audio_io_restarts, forKey: .audio_io_restarts)
                try row.encodeIfPresent(s.audio_io_status, forKey: .audio_io_status)
            }
            try row.encodeIfPresent(CallQuality.safeTransport(s.transport), forKey: .transport)
            try row.encodeIfPresent(s.rtt_ms, forKey: .rtt_ms)
            try row.encodeIfPresent(s.remote_rtt_ms, forKey: .remote_rtt_ms)
            try row.encodeIfPresent(s.jitter_ms, forKey: .jitter_ms)
            try row.encodeIfPresent(s.packets_received, forKey: .packets_received)
            try row.encodeIfPresent(s.packets_lost, forKey: .packets_lost)
            try row.encodeIfPresent(s.packets_sent, forKey: .packets_sent)
            try row.encodeIfPresent(s.remote_lost, forKey: .remote_lost)
            try row.encodeIfPresent(s.stream_epoch, forKey: .stream_epoch)
            try row.encodeIfPresent(s.outbound_epoch, forKey: .outbound_epoch)
            try row.encodeIfPresent(s.buffer_ms, forKey: .buffer_ms)
            try row.encodeIfPresent(s.buffer_target_ms, forKey: .buffer_target_ms)
            try row.encodeIfPresent(s.concealment_pct, forKey: .concealment_pct)
            try row.encodeIfPresent(s.accelerated_pct, forKey: .accelerated_pct)
            try row.encodeIfPresent(s.queue_ms, forKey: .queue_ms)
            try row.encodeIfPresent(s.tx_queue_ms, forKey: .tx_queue_ms)
            try row.encodeIfPresent(s.dropped, forKey: .dropped)
            try row.encodeIfPresent(s.tx_dropped, forKey: .tx_dropped)
            try row.encodeIfPresent(s.write_errors, forKey: .write_errors)
            try row.encodeIfPresent(s.rx_errors, forKey: .rx_errors)
            try row.encodeIfPresent(s.route_switches, forKey: .route_switches)
            try row.encodeIfPresent(s.route_switch_max_ms, forKey: .route_switch_max_ms)
            try row.encodeIfPresent(s.tx_write_max_ms, forKey: .tx_write_max_ms)
            try row.encodeIfPresent(s.rx_gap_ms, forKey: .rx_gap_ms)
            try row.encodeIfPresent(s.rx_fill_frames, forKey: .rx_fill_frames)
            try row.encodeIfPresent(s.tx_skipped, forKey: .tx_skipped)
        }
    }
}

/// Select one leg at a time. The first point is a baseline: a window ending
/// just after answer also contains ringback, so it cannot describe speech alone.
struct QualitySeries {
    let rows: [CallQuality]
    let boundaries: Set<Int>
    let scoped: Bool

    init(_ samples: [CallQuality], phase: CallQualityPhase? = nil) {
        scoped = phase != nil
        let leg = samples.filter { $0.call_id == samples.first?.call_id && $0.source == samples.first?.source }
        guard let phase else {
            rows = leg
            boundaries = []
            return
        }
        var selected = [CallQuality]()
        var starts = Set<Int>()
        var previous: Int64?
        for var row in leg {
            guard row.phase == phase.rawValue, let time = row.sampled_at_ms else {
                previous = nil
                continue
            }
            if previous.map({ time <= $0 || time - $0 > 5_500 }) ?? true {
                starts.insert(selected.count)
                row.buffer_ms = nil
                row.buffer_target_ms = nil
                row.accelerated_pct = nil
                row.concealment_pct = nil
                row.queue_ms = nil
                row.tx_queue_ms = nil
                row.tx_write_max_ms = nil
                row.rx_gap_ms = nil
            }
            // A cumulative maximum cannot be attributed to a particular interval.
            row.route_switch_max_ms = nil
            selected.append(row)
            previous = time
        }
        rows = selected
        boundaries = starts
    }
}

/// Device counters are deltas since the last sample. A silence-filled block
/// advances the WebRTC clock but is not evidence of hardware capture.
struct LocalAudioSummary {
    let inputGap, outputGap, peakQueue, fill, compressed, discarded, errors: Int?

    init?(_ series: QualitySeries) {
        let rows = series.rows.enumerated().compactMap { index, row -> CallQuality? in
            guard row.source == "ios", !series.boundaries.contains(index),
                  row.mic_samples != nil else { return nil }
            return row
        }
        guard !rows.isEmpty else { return nil }
        func sum(_ key: KeyPath<CallQuality, Int?>) -> Int? {
            let values = rows.compactMap { counter($0[keyPath: key]) }
            return values.isEmpty ? nil : values.reduce(0,+)
        }
        func ms(_ samples: Int?) -> Int? { samples.map { ($0 + 24) / 48 } }
        inputGap = rows.compactMap { counter($0.mic_gap_ms) }.max()
        outputGap = rows.compactMap { counter($0.speaker_gap_ms) }.max()
        peakQueue = ms(rows.compactMap { counter($0.speaker_queue_peak_samples) }.max())
        fill = ms(sum(\.mic_fill_samples))
        compressed = ms(sum(\.speaker_compressed_samples))
        discarded = ms(sum(\.speaker_discard_samples))
        errors = sum(\.audio_io_errors)
    }
}

private func counter(_ value: Int?) -> Int? {
    guard let value, (0...Int(Int32.max)).contains(value) else { return nil }
    return value
}

private func packetLoss(count: Int, lost: Int, sent: Bool) -> Double? {
    // Sent already includes missing packets. Received excludes them.
    let expected = sent ? count : count + lost
    guard expected > 0, lost <= expected else { return nil }
    return Double(lost) * 100 / Double(expected)
}

/// Pass a single source in chronological order. Counter totals use the latest values
/// in each stream, so a repeat observation does not count packets twice.
public struct CallQualitySummary: Sendable {
    public let latest: CallQuality?
    public let lossPct, remoteLossPct: Double?
    public let avgRttMs, maxRttMs, avgJitterMs, maxJitterMs: Double?
    public let avgBufferMs, maxBufferMs, avgConcealmentPct: Double?
    public let avgTargetMs, avgAcceleratedPct: Double?
    public let received, lost, sent, remoteLost: Int?
    public let dropped, txDropped, writeErrors, rxErrors: Int?
    public let routeSwitches, maxSwitchMs, maxWriteMs, maxGapMs, fillFrames, skippedFrames: Int?

    public init(samples: [CallQuality]) {
        self.init(series: QualitySeries(samples))
    }

    init(series: QualitySeries) {
        let rows = series.rows
        latest = rows.last
        typealias Field = KeyPath<CallQuality, Int?>
        // packetsLost can decrease when a late packet arrives. Only a changed epoch
        // or a rollback in received/sent packets is a new baseline for that direction.
        func total(_ field: Field, resetsWith clock: Field? = nil, pairedWith other: Field? = nil) -> Int? {
            let direction = clock ?? field
            // Queue and write counters are call-wide. Only RTP counters have stream epochs.
            let epochKey: Field?
            if direction == \CallQuality.packets_received { epochKey = \.stream_epoch }
            else if direction == \CallQuality.packets_sent { epochKey = \.outbound_epoch }
            else { epochKey = nil }
            var sum: Int?
            var completed = 0
            var baseline: Int?
            var lastCount: Int?
            var epoch: Int?
            for (index, row) in rows.enumerated() {
                let count = counter(row[keyPath: direction])
                let nextEpoch = epochKey.flatMap { row[keyPath: $0] }
                if series.boundaries.contains(index) || (nextEpoch != nil && epoch != nil && nextEpoch != epoch)
                    || (count.map { $0 < (lastCount ?? 0) } == true) {
                    completed = sum ?? 0
                    baseline = nil
                    lastCount = nil
                    epoch = nil
                }
                if let nextEpoch { epoch = nextEpoch }
                if let count { lastCount = count }
                if let other, counter(row[keyPath: other]) == nil { continue }
                guard let next = counter(row[keyPath: field]) else { continue }
                if series.scoped, baseline == nil {
                    baseline = next
                    continue
                }
                // Late arrivals can reduce loss below this phase's baseline.
                // Credit them only within that portion of the stream.
                sum = completed + max(0, next - (baseline ?? 0))
            }
            return sum
        }
        func ratio(_ count: Field, _ lost: Field, sent: Bool) -> Double? {
            guard let n = total(count, pairedWith: lost),
                  let l = total(lost, resetsWith: count, pairedWith: count) else { return nil }
            return packetLoss(count: n, lost: l, sent: sent)
        }
        func average(_ values: [Double]) -> Double? {
            values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
        }
        received = total(\.packets_received)
        lost = total(\.packets_lost, resetsWith: \.packets_received)
        sent = total(\.packets_sent)
        remoteLost = total(\.remote_lost, resetsWith: \.packets_sent)
        lossPct = ratio(\.packets_received, \.packets_lost, sent: false)
        remoteLossPct = ratio(\.packets_sent, \.remote_lost, sent: true)
        dropped = total(\.dropped)
        txDropped = total(\.tx_dropped)
        writeErrors = total(\.write_errors)
        rxErrors = total(\.rx_errors)
        routeSwitches = total(\.route_switches)
        fillFrames = total(\.rx_fill_frames)
        skippedFrames = total(\.tx_skipped)
        maxSwitchMs = rows.compactMap { counter($0.route_switch_max_ms) }.max()
        maxWriteMs = rows.compactMap { counter($0.tx_write_max_ms) }.max()
        maxGapMs = rows.compactMap { counter($0.rx_gap_ms) }.max()
        let rtt = rows.compactMap(\.effectiveRttMs).map(Double.init)
        let jitter = rows.compactMap { counter($0.jitter_ms) }.map(Double.init)
        avgRttMs = average(rtt)
        maxRttMs = rtt.max()
        avgJitterMs = average(jitter)
        maxJitterMs = jitter.max()
        let buffer = rows.compactMap { counter($0.buffer_ms) }.map(Double.init)
        avgBufferMs = average(buffer)
        maxBufferMs = buffer.max()
        avgTargetMs = average(rows.compactMap { counter($0.buffer_target_ms) }.map(Double.init))
        avgAcceleratedPct = average(rows.compactMap(\.accelerated_pct).filter { (0...100).contains($0) })
        avgConcealmentPct = average(rows.compactMap(\.concealment_pct).filter { (0...100).contains($0) })
    }
}

/// RTCStatistics values are cumulative except jitter and RTT (seconds). Stream
/// identifiers stay in memory and never leave this reducer.
struct RTCQualityMeter {
    // Transient evidence for the local recovery logic. Never persist candidate IDs.
    struct Checks {
        let pairID: String
        let sent: UInt64
        let answered: UInt64
    }

    struct Reading {
        var inboundID: String?
        var outboundID: String?
        var transport: String?
        var rtt: Double?
        var remoteRtt: Double?
        var jitter: Double?
        var received: Int?
        var lost: Int?
        var sent: Int?
        var remoteLost: Int?
        var concealed: Double?
        var totalSamples: Double?
        var bufferDelay: Double?
        var emitted: Double?
        var targetDelay: Double?
        var removed: Double?
        var checks: Checks?
        var reportUs: Double?
        var sampledMs: Int64?
        var uptime: TimeInterval?
        var sourceID: String?
        var captureDuration: Double?
        var muted: Bool?
    }

    private struct Stream {
        private var id: String?
        private var packets: Int?
        private(set) var epoch = 1

        // Do not turn a missing or first observation into a new stream.
        mutating func observe(_ newID: String?, _ count: Int?) {
            let replaced = id != nil && newID != nil && id != newID
            let rolledBack = count.map { $0 < (packets ?? 0) } == true
            if replaced || rolledBack {
                epoch += 1
                packets = nil
            }
            if let newID { id = newID }
            if let count { packets = count }
        }
    }

    private var previous: Reading?
    private var inbound = Stream()
    private var outbound = Stream()

    mutating func pause() {
        previous = nil
    }

    mutating func sample(_ input: Reading, callID: String) -> CallQuality? {
        guard input.received != nil || input.sent != nil || input.rtt != nil || input.remoteRtt != nil else {
            pause()
            return nil
        }
        let previousEpoch = inbound.epoch
        let previousOutbound = outbound.epoch
        inbound.observe(input.inboundID, counter(input.received))
        outbound.observe(input.outboundID, counter(input.sent))
        let last = previousEpoch == inbound.epoch ? previous : nil
        let lastSent = previousOutbound == outbound.epoch ? previous : nil
        previous = input
        func milliseconds(_ seconds: Double?) -> Int? {
            guard let seconds, seconds.isFinite, seconds >= 0, seconds * 1000 <= Double(Int32.max) else { return nil }
            return Int((seconds * 1000).rounded())
        }
        func window(_ field: KeyPath<Reading, Double?>, per units: KeyPath<Reading, Double?>) -> Double? {
            guard let last, let value = input[keyPath: field], let before = last[keyPath: field],
                  let count = input[keyPath: units], let prior = last[keyPath: units],
                  value.isFinite, before >= 0, value >= before, count.isFinite, prior >= 0, count > prior else { return nil }
            return (value - before) / (count - prior)
        }
        var result = CallQuality(call_id: callID, source: "ios")
        result.stream_epoch = inbound.epoch
        result.outbound_epoch = outbound.epoch
        result.stats_at_ms = input.sampledMs
        if let us = input.reportUs, let callback = input.sampledMs, us.isFinite, us > 0,
           abs(us / 1000 - Double(callback)) < 60_000 {
            result.stats_report_ms = Int64(us / 1000)
        }
        result.capture_muted = input.muted
        if let before = lastSent?.uptime, let now = input.uptime, now > before {
            result.stats_window_ms = milliseconds(now - before)
            if let id = input.sourceID, id == lastSent?.sourceID,
               input.muted == lastSent?.muted,
               let duration = input.captureDuration, let old = lastSent?.captureDuration, old >= 0 {
                result.capture_ms = milliseconds(duration - old)
            }
        }
        result.transport = CallQuality.safeTransport(input.transport)
        result.rtt_ms = milliseconds(input.rtt)
        result.remote_rtt_ms = milliseconds(input.remoteRtt)
        result.jitter_ms = milliseconds(input.jitter)
        result.packets_received = counter(input.received)
        result.packets_lost = counter(input.lost)
        result.packets_sent = counter(input.sent)
        result.remote_lost = counter(input.remoteLost)
        result.buffer_ms = milliseconds(window(\.bufferDelay, per: \.emitted))
        result.buffer_target_ms = milliseconds(window(\.targetDelay, per: \.emitted))
        if let ratio = window(\.removed, per: \.totalSamples), ratio <= 1 {
            result.accelerated_pct = ratio * 100
        }
        if let ratio = window(\.concealed, per: \.totalSamples), ratio <= 1 {
            result.concealment_pct = ratio * 100
        }
        return result
    }
}
