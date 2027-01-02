@testable import CellBridgeCore
import Foundation
import SQLite3
import Testing

@Suite("Call line continuity")
struct CallLineTests {
    private let second = CallLineIdentity(subID: 2, slotIndex: 1, label: "SIM2 Work")
    private let unknown = CallLineIdentity(subID: nil, slotIndex: nil, label: nil)

    private func record(_ line: CallLineIdentity, direction: String = "inbound") -> CallLogEntryWire {
        CallLogEntryWire(endedCallID: "sample", isOutgoing: direction == "outbound", line: line,
                         remoteNumber: "", reason: .unspecified, startedAt: Date(timeIntervalSince1970: 100),
                         connectedAt: Date(timeIntervalSince1970: 115), endedAt: Date(timeIntervalSince1970: 155))
    }

    @Test("Push, ringing, active state and snapshots can arrive in either order")
    func merge() {
        let push = DecryptedVoIPPayload(call_id: "sample", caller_number: "", sub_id: 2,
                                        slot_index: 1, sim_label: "SIM2 Work")
        let fromPush = CallLineIdentity(subID: push.sub_id, slotIndex: push.slot_index, label: push.sim_label)
        let sparse = CallLineIdentity(subID: 2, slotIndex: nil, label: nil)
        #expect(sparse.fillingMissing(from: fromPush) == second)
        #expect(fromPush.fillingMissing(from: sparse) == second)
        #expect(unknown.fillingMissing(from: second) == second)
        #expect(second.fillingMissing(from: unknown) == second)
        let corrected = CallLineIdentity(subID: 10, slotIndex: 0, label: nil)
        #expect(corrected.fillingMissing(from: fromPush) == corrected)
        let moved = CallLineIdentity(subID: 2, slotIndex: 0, label: nil)
        #expect(moved.fillingMissing(from: fromPush) == moved)
    }

    @Test("Only exact gateway tags identify missing slots, including eSIMs")
    func tagsAndUnknown() throws {
        let store = LocalBridgeStore(customPath: ":memory:")
        for invalid in ["SIM", "O2", "SIM20", "eSIM2", "SIM2foo", "Carrier SIM2"] {
            #expect(CallLineIdentity.taggedSlot(invalid) == nil)
        }
        #expect(CallLineIdentity.taggedSlot("SIM1 O2") == 0)
        #expect(CallLineIdentity.taggedSlot("SIM2(eSIM) Work") == 1)
        #expect(CallLineIdentity(subID: 2, slotIndex: 0, label: "SIM2").slotIndex == 0)
        store.upsertCallLogs([record(unknown)], localEnd: true)
        let row = try #require(store.loadRecentCalls().first)
        #expect(row.slot_index == nil && row.sub_id == nil && row.sim_label == nil)
        #expect(row.historySlot(in: []) == nil)
        #expect(CallLineDisplay(subID: -1, label: "", sims: []).slotNumber == nil)

        let json = #"{"call_id":"sample","sub_id":10,"sim_label":"SIM1 O2"}"#
        let proto = try JSONDecoder().decode(CallLogEntryWire.self, from: Data(json.utf8))
        #expect(proto.slot_index == nil)
        store.upsertCallLogs([proto])
        #expect(store.loadRecentCalls().first?.slot_index == 0)
    }

    @Test("Local hangup and reconnection keep SIM2, even after a SIM swap",
          arguments: ["inbound", "outbound"])
    func history(direction: String) throws {
        let store = LocalBridgeStore(customPath: ":memory:")
        let json = #"[{"sub_id":10,"slot_index":0},{"sub_id":2,"slot_index":1}]"#
        var sims = try JSONDecoder().decode([SimCardStatusWire].self, from: Data(json.utf8))
        let live = CallLineDisplay(subID: 2, label: "SIM2 Work", slotIndex: 1, sims: sims)
        #expect(live.slotNumber == 2)
        let row = record(second, direction: direction)
        #expect(row.slot_index == 1 && row.sub_id == 2 && row.sim_label == second.label)
        #expect(row.answered_at_ms?.value == 115000 && row.ended_at_ms?.value == 155000)
        store.upsertCallLogs([row], localEnd: true)
        #expect(store.loadRecentCalls().first?.historySlot(in: sims) == 1)
        store.upsertCallLogs([row])
        let stale = CallLineIdentity(subID: 10, slotIndex: 0, label: "SIM1 Home")
        store.upsertCallLogs([record(stale, direction: direction)], localEnd: true)
        store.upsertCallLogs([record(unknown, direction: direction)])
        sims[0].slot_index = 1
        sims[1].slot_index = 0
        let saved = try #require(store.loadRecentCalls().first)
        #expect(saved.direction == direction)
        #expect(saved.sub_id == 2 && saved.slot_index == 1)
        #expect(saved.historySlot(in: sims) == 1)
        #expect(saved.historyCarrier(in: sims) == "Work")
    }

    @Test("Relay line wins even when local and server writes race")
    func concurrentUpdates() throws {
        let store = LocalBridgeStore(customPath: ":memory:")
        let relay = record(second)
        let local = record(CallLineIdentity(subID: 10, slotIndex: 0, label: "SIM1"))
        DispatchQueue.concurrentPerform(iterations: 20) { index in
            let isLocal = index.isMultiple(of: 2)
            store.upsertCallLogs([isLocal ? local : relay], localEnd: isLocal)
        }
        let rows = store.loadRecentCalls()
        #expect(rows.count == 1)
        let saved = try #require(rows.first)
        #expect(saved.sub_id == 2 && saved.slot_index == 1 && saved.sim_label == second.label)
    }

    @Test("Opening a pre-fix database corrects only falsely zeroed SIM2 records, once")
    func repair() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("history.sqlite").path
        do {
            let store = LocalBridgeStore(customPath: path)
            let labels = ["SIM2 Work", "SIM2", "SIM2(eSIM) Work", "SIM2(eSIM)", "SIM1 Work", "SIM20", "O2"]
            store.upsertCallLogs(labels.map {
                CallLogEntryWire(call_id: $0, sub_id: 2, slot_index: 0, sim_label: $0)
            })
            store.saveCallQuality(.init(call_id: "SIM2", source: "ios", buffer_ms: 80, sampled_at_ms: 1))
        }
        var db: OpaquePointer?
        try #require(sqlite3_open(path, &db) == SQLITE_OK)
        let result = sqlite3_exec(db, "DELETE FROM local_settings_kv WHERE key = 'call_slot_repair_v1'", nil, nil, nil)
        sqlite3_close(db)
        try #require(result == SQLITE_OK)
        do {
            let store = LocalBridgeStore(customPath: path)
            let rows = store.loadRecentCalls()
            #expect(rows.count == 7)
            #expect(Set(rows.filter { $0.slot_index == 1 }.map(\.call_id)) ==
                    ["SIM2 Work", "SIM2", "SIM2(eSIM) Work", "SIM2(eSIM)"])
            #expect(rows.allSatisfy { $0.sub_id == 2 })
            #expect(store.callQualityHistory(callID: "SIM2").first?.buffer_ms == 80)
            store.upsertCallLogs([.init(call_id: "SIM2", sub_id: 2, slot_index: 0, sim_label: "SIM2")])
        }
        let reopened = LocalBridgeStore(customPath: path)
        #expect(reopened.loadRecentCalls().first { $0.call_id == "SIM2" }?.slot_index == 0)
    }
}
