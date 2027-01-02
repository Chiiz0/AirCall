@testable import CellBridgeCore
import Foundation
import Testing

@Suite("Call audio route and capture")
struct AudioRouteTests {
    @Test("Only the last explicit request may apply after activation or rapid taps")
    func rapidTaps() throws {
        var state = SpeakerRouteState()
        let beforeActivation = state.select(true)
        #expect(beforeActivation == nil)
        #expect(state.request == nil)
        state.activate(at: 1_000)
        let early = try #require(state.request)
        #expect(early.enabled)
        let duplicate = state.select(true)
        #expect(duplicate == nil)
        let lastTap = state.select(false)
        let final = try #require(lastTap)
        let lateNotification = state.observe(speaker: true)
        #expect(!lateNotification)
        let staleCompletion = state.complete(early, result: .applied)
        #expect(!staleCompletion)
        #expect(state.request == final)
        let accepted = state.complete(final, result: .applied)
        #expect(accepted)
        let updated = state.observe(speaker: false)
        #expect(updated)
        #expect(state.request == nil)
    }

    @Test("An accessory preempts a pending override even while interrupted")
    func externalRoute() throws {
        var state = SpeakerRouteState()
        state.activate(at: 1_000)
        #expect(state.request == nil)
        let speakerRequest = state.select(true)
        let early = try #require(speakerRequest)
        let interrupted = state.interrupt(true)
        #expect(interrupted == nil)
        let accessory = state.accessoryConnected()
        #expect(accessory == nil)
        let previousOverride = state.complete(early, result: .applied)
        #expect(!previousOverride)
        let restored = state.interrupt(false)
        let release = try #require(restored)
        #expect(!release.enabled)
        let released = state.complete(release, result: .applied)
        #expect(released)
        let additionalAccessory = state.accessoryConnected()
        #expect(additionalAccessory == nil)
        let manualRequest = state.select(true)
        let manual = try #require(manualRequest)
        let manualApplied = state.complete(manual, result: .applied)
        #expect(manualApplied)
        let automaticSwitch = state.observe(speaker: false)
        #expect(automaticSwitch)
        let interruptedAgain = state.interrupt(true)
        #expect(interruptedAgain == nil)
        let restoredAgain = state.interrupt(false)
        #expect(restoredAgain == nil)
    }

    @Test("Close and deactivation invalidate pending work, including repeated targets in a new call")
    func invalidate() throws {
        var state = SpeakerRouteState()
        state.activate(at: 1_000)
        let oldGeneration = state.generation
        let oldRequest = state.select(true)
        let pending = try #require(oldRequest)
        state.invalidate(deactivate: false)
        let afterClose = state.complete(pending, result: .applied)
        #expect(!afterClose)
        #expect(state.generation != oldGeneration)
        state.invalidate(deactivate: true)
        let afterDeactivation = state.observe(speaker: true)
        #expect(!state.active && state.activatedAt == nil)
        #expect(!afterDeactivation)
        state.activate(at: 1_000)
        #expect(state.request == nil)
        let newRequest = state.select(true)
        let next = try #require(newRequest)
        #expect(next != pending)
        let staleCompletion = state.complete(pending, result: .applied)
        #expect(!staleCompletion)
        let failedCompletion = state.complete(next, result: .failed)
        #expect(failedCompletion)
        let began = state.interrupt(true)
        #expect(began == nil)
        let ended = state.interrupt(false)
        #expect(ended == nil)
    }

    @Test("Only a leftover app override is released, not a system route or a new explicit choice")
    func speakerOwnership() throws {
        var state = SpeakerRouteState()
        state.activate(at: 500)
        #expect(state.activatedAt == 500)
        let systemSpeaker = state.releasePreviousOverride(speaker: true)
        #expect(systemSpeaker == nil)
        let originalRequest = state.select(true)
        let old = try #require(originalRequest)
        state.invalidate(deactivate: true)
        let stale = state.complete(old, result: .applied)
        #expect(!stale)
        state.activate(at: 2_000)
        let release = state.releasePreviousOverride(speaker: true)
        #expect(release?.enabled == false)
        state.invalidate(deactivate: true)
        state.select(true)
        state.activate(at: 4_000)
        let later = state.releasePreviousOverride(speaker: true)
        #expect(later == nil)
        #expect(state.request?.enabled == true)
    }

    @Test("Separate route events preserve simultaneous wall timestamps and exclude hardware identity")
    func eventExport() throws {
        var log = AudioRouteJournal(callID: "private-session")
        let first = AudioRouteJournal.Format(rateHz: 48_000, bufferUs: 20_000, inputs: 1, outputs: 1)
        let other = AudioRouteJournal.Format(rateHz: 16_000, bufferUs: 10_000, inputs: 1, outputs: 2)
        let initialReading = log.changed(to: first)
        #expect(!initialReading)
        let repeatedReading = log.changed(to: first)
        #expect(!repeatedReading)
        let request = log.row(.request, at: 4_000, requested: false)
        let changed = log.changed(to: other)
        #expect(changed)
        let noticed = log.row(.routeChanged, at: 4_000, reason: 4, speaker: false)
        let format = log.row(.formatChanged, at: 4_000, speaker: false)
        let store = LocalBridgeStore(customPath: ":memory:")
        for var event in [request, noticed, format] {
            event.stampReceipt(nowMs: 5_000)
            store.saveCallQuality(event)
        }
        let samples = store.callQualityHistory(callID: log.callID)
        #expect(samples.compactMap(\.sampled_at_ms) == [4000, 4001, 4002])
        #expect(samples.allSatisfy { $0.source == "ios_audio" && $0.route_at_ms == 4_000 })
        let data = try JSONEncoder().encode(CallQualityExport(callID: log.callID, samples: samples))
        #expect(!String(decoding: data, as: UTF8.self).contains("private-"))
        let doc = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rows = try #require(doc["samples"] as? [[String: Any]])
        #expect(rows.compactMap { $0["route_event"] as? Int } == [1, 5, 6])
        #expect(rows.first?["speaker_requested"] as? Bool == false)
        #expect(rows.last?["sample_rate_hz"] as? Int == 16_000)
        #expect(rows.last?["output_channels"] as? Int == 2)
    }

    @Test("Capture continuity uses microphone time and callback time independently of MainActor delays")
    func capture() throws {
        var meter = RTCQualityMeter()
        var input = RTCQualityMeter.Reading(outboundID: "private-track", sent: 206, reportUs: 4_500_000,
                                            sampledMs: 4_505, uptime: 4.5, sourceID: "private-microphone",
                                            captureDuration: 3.5, muted: false)
        let baseline = meter.sample(input, callID: "private-call")
        let first = try #require(baseline)
        #expect(first.capture_ms == nil && first.stats_window_ms == nil)
        input.sent = 253
        input.reportUs = 5_500_000
        input.sampledMs = 5_505
        input.uptime = 5.5
        input.captureDuration = 4.23
        let updated = meter.sample(input, callID: "private-call")
        var next = try #require(updated)
        next.main_delay_ms = 333
        next.stampReceipt(nowMs: 5_838)
        #expect(next.sampled_at_ms == 5_505 && next.stats_at_ms == 5_505)
        #expect(next.stats_report_ms == 5_500)
        #expect(next.capture_ms == 730 && next.stats_window_ms == 1_000)
        let data = try JSONEncoder().encode(CallQualityExport(callID: next.call_id, samples: [next]))
        #expect(!String(decoding: data, as: UTF8.self).contains("private-"))
        let doc = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rows = try #require(doc["samples"] as? [[String: Any]])
        #expect(rows.first?["capture_ms"] as? Int == 730)
        #expect(rows.first?["capture_muted"] as? Bool == false)
        #expect(rows.first?["main_delay_ms"] as? Int == 333)
        var remote = CallQuality(call_id: "a", source: "android", sampled_at_ms: 100, stats_at_ms: 1)
        remote.stampReceipt(nowMs: 2_000)
        #expect(remote.sampled_at_ms == 2_000)
    }

    @Test("Missing, reset, held or replaced microphone counters do not imply silent capture")
    func counterBoundaries() {
        var meter = RTCQualityMeter()
        var input = RTCQualityMeter.Reading(outboundID: "one", sent: 10, uptime: 1,
                                            sourceID: "first", captureDuration: 2, muted: false)
        func sample() -> Int? {
            defer { input.uptime = (input.uptime ?? 0) + 1 }
            return meter.sample(input, callID: "a")?.capture_ms
        }
        #expect(sample() == nil)
        #expect(sample() == 0)
        input.captureDuration = 0
        #expect(sample() == nil)
        input.captureDuration = 1
        input.muted = true
        #expect(sample() == nil)
        input.sourceID = "second"
        #expect(sample() == nil)
        input.sent = 1
        #expect(sample() == nil)
        input.outboundID = "two"
        #expect(sample() == nil)
        meter.pause()
        #expect(sample() == nil)
        input.captureDuration = nil
        #expect(sample() == nil)
        input.captureDuration = 3
        #expect(sample() == nil)
        input.captureDuration = .infinity
        #expect(sample() == nil)
    }

    @Test("Clock fill, physical capture and output backlog are distinct in export and UI")
    func deviceCounters() throws {
        var row = CallQuality(call_id: "private", source: "ios", sampled_at_ms: 100)
        #expect(LocalAudioSummary(QualitySeries([row])) == nil)
        row.phase = "active"
        row.mic_samples = 36_480
        row.mic_fill_samples = 14_400
        row.mic_gap_ms = 326
        row.speaker_gap_ms = 320
        row.speaker_queue_peak_samples = 16_800
        row.speaker_compressed_samples = 480
        row.speaker_discard_samples = 0
        row.audio_io_errors = 0
        var next = row
        next.sampled_at_ms = 1100
        next.mic_gap_ms = 20
        next.mic_fill_samples = 0
        next.speaker_compressed_samples = 4_800
        let summary = try #require(LocalAudioSummary(QualitySeries([row,next])))
        #expect(summary.inputGap == 326 && summary.outputGap == 320)
        #expect(summary.peakQueue == 350 && summary.fill == 300)
        #expect(summary.compressed == 110 && summary.discarded == 0)
        let inPhase = try #require(LocalAudioSummary(QualitySeries([row,next], phase: .active)))
        #expect(inPhase.inputGap == 20 && inPhase.fill == 0)
        let raw = try JSONEncoder().encode(CallQualityExport(callID: "private", samples: [row]))
        let object = try #require(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        let sample = try #require((object["samples"] as? [[String: Any]])?.first)
        #expect(sample["mic_samples"] as? Int == 36480)
        #expect(sample["mic_fill_samples"] as? Int == 14400)
        #expect(sample["speaker_queue_peak_samples"] as? Int == 16800)
        #expect(sample["speaker_discard_samples"] as? Int == 0)
        #expect(sample["call_id"] == nil)
        row.source = "android"
        #expect(LocalAudioSummary(QualitySeries([row])) == nil)
    }
}
