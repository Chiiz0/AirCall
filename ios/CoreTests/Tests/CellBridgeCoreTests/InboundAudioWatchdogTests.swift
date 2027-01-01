@testable import CellBridgeCore
import Foundation
import Testing

@Suite("WebRTC inbound audio recovery")
struct InboundAudioWatchdogTests {
    private let initial = "v=0\r\no=- 128 1 IN IP4 0.0.0.0\r\n"
    private let restart = "v=0\r\no=- 128 2 IN IP4 0.0.0.0\r\n"
    private let answer = "v=0\r\no=- 291 1 IN IP4 0.0.0.0\r\na=ice-ufrag:first\r\n"

    @Test("Lost answers retry the pending offer with backoff and stop after acceptance")
    func lostAnswer() {
        var offer = OfferRecovery()
        offer.sent(initial, now: 0)
        #expect(offer.isPending(initial + "a=end-of-candidates\r\n"))
        #expect(!offer.isPending(restart))
        #expect(offer.retryDue(now: 3.9) == false)
        #expect(offer.retryDue(now: 4) == true)
        #expect(offer.retryDue(now: 11) == false)
        #expect(offer.retryDue(now: 12) == true)
        #expect(offer.retryDue(now: 27.9) == false)
        #expect(offer.retryDue(now: 28) == true)
        #expect(offer.beginAnswer(answer, previous: nil) == true)
        #expect(offer.beginAnswer(answer, previous: nil) == false)
        #expect(offer.retryDue(now: 60) == false)
        offer.rejectRemote()
        #expect(offer.retryDue(now: 60) == true)
        offer.accepted(answer)
        #expect(!offer.isPending(initial))
        #expect(offer.retryDue(now: 100) == false)
    }

    @Test("An earlier reply cannot satisfy an ICE restart, including a reissued Pion answer")
    func lateAnswer() {
        var offer = OfferRecovery()
        offer.accepted(answer)
        offer.sent(restart, now: 5)
        let duplicate = answer.replacingOccurrences(of: "291 1", with: "291 2")
        let fresh = duplicate.replacingOccurrences(of: "first", with: "second")
        #expect(offer.beginAnswer(answer, previous: answer) == false)
        #expect(offer.beginAnswer(duplicate, previous: answer) == false)
        #expect(offer.isPending(restart))
        #expect(offer.beginAnswer(fresh, previous: answer) == true)
        #expect(!offer.isPending(restart))
        offer.accepted(fresh)
        #expect(offer.retryDue(now: 12) == false)
    }

    @Test("Server restart supersedes a pending offer but old revisions cannot be re-applied")
    func simultaneousRestarts() {
        var offer = OfferRecovery()
        offer.accepted(answer)
        offer.sent(restart, now: 0)
        let updated = answer.replacingOccurrences(of: "291 1", with: "291 2")
        #expect(offer.beginRemoteOffer(answer, negotiated: false) == false)
        #expect(offer.beginRemoteOffer(updated, negotiated: false) == true)
        #expect(!offer.isPending(restart))
        #expect(offer.beginRemoteOffer(updated, negotiated: false) == false)
        offer.accepted(updated)
        #expect(offer.beginRemoteOffer(updated, negotiated: true) == false)
        let replacement = answer.replacingOccurrences(of: "291 1", with: "292 1")
        #expect(offer.beginRemoteOffer(replacement, negotiated: true) == true)
    }

    @Test("A handoff or disconnect blocked by cooldown or hold remains eligible later")
    func deferredRestart() {
        var watch = InboundAudioWatchdog()
        #expect(watch.beginRestart(negotiated: true, now: 0) == true)
        watch.needsHandoff = true
        #expect(watch.beginRestart(negotiated: true, now: 3) == false)
        watch.onHold = true
        #expect(!watch.needsRestart(failed: true, now: 8))
        watch.onHold = false
        #expect(watch.needsRestart(failed: false, now: 10))
        #expect(watch.beginRestart(negotiated: true, now: 10) == true)
        #expect(!watch.needsRestart(failed: false, now: 11))
        watch.disconnectedAt = 11
        #expect(!watch.needsRestart(failed: false, now: 12.2))
        #expect(watch.needsRestart(failed: false, now: 12.25))
        #expect(watch.needsRestart(failed: false, now: 15))
        #expect(watch.beginRestart(negotiated: true, now: 15) == false)
        #expect(watch.needsRestart(failed: false, now: 18))
        watch.disconnectedAt = nil
        #expect(!watch.needsRestart(failed: false, now: 19))
    }

    @Test("Only stalled audio and two unanswered probes on the same path can restart early")
    func probeEvidence() {
        var watch = InboundAudioWatchdog()
        func sample(_ time: Int, _ sent: UInt64, _ answers: UInt64, pair: String = "wifi",
                    packets: UInt64 = 42) -> Bool {
            watch.observe(packets: packets, concealed: UInt64(time) * 48_000, playing: true, now: Double(time),
                          checks: .init(pairID: pair, sent: sent, answered: answers))
        }
        #expect(!sample(0, 20, 18))
        #expect(!sample(1, 21, 18))
        #expect(sample(2, 22, 18))
        #expect(watch.beginRestart(negotiated: true, now: 2) == true)
        #expect(!sample(3, 24, 20))
        #expect(!sample(4, 25, 20))
        #expect(!sample(5, 26, 21))
        #expect(!sample(6, 27, 21, packets: 43))
        #expect(!sample(7, 28, 21, packets: 43))
        #expect(!sample(8, 29, 21, pair: "other", packets: 43))
        #expect(!sample(9, 30, 21, pair: "other", packets: 43))
        watch.resetSamples()
        #expect(!sample(10, 31, 21))
        #expect(!sample(11, 32, 21))
        #expect(!sample(12, 32, 21))
        #expect(!sample(13, 0, 0))
    }

    @Test("Short disconnects clear before the next recovery attempt")
    func transientDisconnect() {
        var watch = InboundAudioWatchdog()
        watch.disconnectedAt = 2
        #expect(!watch.needsRestart(failed: false, now: 3))
        watch.disconnectedAt = nil
        #expect(!watch.needsRestart(failed: false, now: 4))
        watch.disconnectedAt = 5
        watch.onHold = true
        #expect(!watch.needsRestart(failed: false, now: 8))
    }

    @Test("Bursty reception and a stats gap cannot alone trigger an audio stall restart")
    func burstThenGap() {
        // Relative times and packet deltas from an affected stream. Exercise even
        // the conservative case where concealment grows and probes go unanswered.
        let trace: [(Double, UInt64)] = [
            (0, 116), (1.07, 121), (2.13, 183), (3.17, 187), (4.20, 194),
            (9.52, 363), (10.58, 389), (11.65, 422), (12.72, 422), (14.85, 532)
        ]
        for stride in [1, 2] {
            var watch = InboundAudioWatchdog()
            for (index, point) in trace.enumerated() where index.isMultiple(of: stride) {
                let stalled = watch.observe(packets: point.1, concealed: UInt64(index * 4800),
                                            playing: true, now: point.0,
                                            checks: .init(pairID: "a", sent: UInt64(index), answered: 0))
                #expect(!stalled)
            }
        }
    }

    @Test("Frozen RTP with four seconds of growing concealment triggers recovery")
    func stalled() {
        var watch = InboundAudioWatchdog()
        #expect(watch.observe(packets: 47, concealed: 960, playing: true, now: 0) == false)
        #expect(watch.observe(packets: 47, concealed: 96960, playing: true, now: 2) == false)
        #expect(watch.observe(packets: 47, concealed: 192960, playing: true, now: 4) == true)
        #expect(watch.beginRestart(negotiated: true, now: 4) == true)
        #expect(watch.beginRestart(negotiated: true, now: 11.9) == false)
        #expect(watch.beginRestart(negotiated: false, now: 12) == false)
        #expect(watch.beginRestart(negotiated: true, now: 12) == true)
    }

    @Test("Silence, partial loss, missing stats and pauses are not network stalls")
    func exclusions() {
        var watch = InboundAudioWatchdog()
        for i in 0...5 {
            #expect(watch.observe(packets: 0, concealed: UInt64(i), playing: true, now: Double(i * 2)) == false)
        }
        for i in 6...10 {
            #expect(watch.observe(packets: UInt64(i), concealed: UInt64(i), playing: true, now: Double(i * 2)) == false)
        }
        #expect(watch.observe(packets: 10, concealed: 10, playing: true, now: 22) == false)
        #expect(watch.observe(packets: 10, concealed: 11, playing: true, now: 24) == false)
        #expect(watch.observe(packets: 10, concealed: nil, playing: true, now: 26) == false)
        #expect(watch.observe(packets: 10, concealed: 20, playing: true, now: 28) == false)
        #expect(watch.observe(packets: 10, concealed: 30, playing: true, now: 30) == false)
        #expect(watch.observe(packets: 10, concealed: 40, playing: false, now: 32) == false)
        #expect(watch.observe(packets: 10, concealed: 50, playing: true, now: 34) == false)
        #expect(watch.observe(packets: 10, concealed: 60, playing: true, now: 36) == false)
        #expect(watch.observe(packets: 10, concealed: 70, playing: true, now: 50) == false)
    }

    @Test("Hold, resume and a new connection start from a fresh baseline")
    func holdAndReplace() {
        var watch = InboundAudioWatchdog()
        #expect(watch.observe(packets: 46, concealed: 20, playing: true, now: 0) == false)
        #expect(watch.observe(packets: 46, concealed: 30, playing: true, now: 2) == false)
        watch.onHold = true
        #expect(watch.observe(packets: 46, concealed: 40, playing: true, now: 4) == false)
        #expect(watch.beginRestart(negotiated: true, now: 4) == false)
        watch.onHold = false
        #expect(watch.observe(packets: 46, concealed: 50, playing: true, now: 6) == false)
        #expect(watch.observe(packets: 46, concealed: 60, playing: true, now: 8) == false)
        watch = InboundAudioWatchdog()
        #expect(watch.observe(packets: 46, concealed: 70, playing: true, now: 10) == false)
    }
}
