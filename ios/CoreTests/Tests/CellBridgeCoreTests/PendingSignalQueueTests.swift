@testable import CellBridgeCore
import Testing

@Suite("Pending WebSocket signals")
struct PendingSignalQueueTests {
    private func offer(_ id: String, _ seq: UInt64) -> BridgeEnvelope {
        var frame = BridgeEnvelope(type: "rtc.sdp")
        frame.seq = ProtoUInt64(seq)
        frame.rtc_sdp = RtcSdpWire(call_id: id, sdp_type: .offer, sdp: "revision-\(seq)", ice_restart: true)
        return frame
    }

    @Test("Offline ICE restarts collapse by call and tolerate late write errors")
    func latestOffer() {
        var queue = PendingSignalQueue()
        #expect(queue.enqueue(offer("a", 1)).isEmpty)
        #expect(queue.enqueue(offer("b", 2)).isEmpty)
        #expect(queue.enqueue(offer("a", 4)).first?.frame.seq == 1)
        #expect(queue.enqueue(offer("a", 3)).first?.frame.seq == 3)
        #expect(queue.drain().map { $0.frame.seq?.value } == [2, 4])
        #expect(queue.drain().isEmpty)
    }

    @Test("An offline cancellation supersedes every pending operation for just that session")
    func cancel() {
        var queue = PendingSignalQueue()
        var dial = BridgeEnvelope(type: "call.dial")
        dial.call_dial = CallDialWire(call_id: "a", sub_id: 1, callee_number: "test")
        var hold = BridgeEnvelope(type: "call.hold")
        hold.call_hold = CallHoldWire(call_id: "a", on_hold: true)
        var end = BridgeEnvelope(type: "call.hangup")
        end.call_hangup = CallHangupWire(call_id: "a")
        for frame in [dial, offer("b", 1), offer("a", 2), hold] {
            #expect(queue.enqueue(frame).isEmpty)
        }
        #expect(queue.enqueue(end).count == 3)
        #expect(queue.enqueue(dial).count == 1)
        #expect(queue.drain().map { $0.frame.type } == ["rtc.sdp", "call.hangup"])
    }

    @Test("Saturation preserves reject and never transfers a completion to another write")
    func overflow() {
        var queue = PendingSignalQueue(limit: 2)
        var end = BridgeEnvelope(type: "call.reject")
        end.call_reject = CallRejectWire(call_id: "a")
        #expect(queue.enqueue(end).isEmpty)
        #expect(queue.enqueue(BridgeEnvelope(type: "sms.outbound"), completion: { _ in }).isEmpty)
        let evicted = queue.enqueue(offer("b", 3))
        #expect(evicted.first?.completion != nil)
        let kept = queue.drain()
        #expect(kept.map { $0.frame.type } == ["call.reject", "rtc.sdp"])
        #expect(kept.allSatisfy { $0.completion == nil })
    }
}
