@testable import CellBridgeCore
import Testing

@Suite("WebRTC inbound audio recovery")
struct InboundAudioWatchdogTests {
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
