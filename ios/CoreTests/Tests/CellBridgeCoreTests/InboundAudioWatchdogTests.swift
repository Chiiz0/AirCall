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
        #expect(!watch.needsRestart(failed: false, now: 14))
        #expect(watch.needsRestart(failed: false, now: 15))
        #expect(watch.beginRestart(negotiated: true, now: 15) == false)
        #expect(watch.needsRestart(failed: false, now: 18))
        watch.disconnectedAt = nil
        #expect(!watch.needsRestart(failed: false, now: 19))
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
