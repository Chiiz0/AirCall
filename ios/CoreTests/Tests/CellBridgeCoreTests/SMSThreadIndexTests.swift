@testable import CellBridgeCore
import Foundation
import SQLite3
import Testing

@Suite("SMS conversation list and search")
struct SMSThreadIndexTests {
    private func message(_ id: String, _ peer: String, _ body: String, at timestamp: Int64,
                         slot: Int32 = 0, outbound: Bool = false, read: Bool = false) -> StoredSMSItem {
        StoredSMSItem(
            msgId: id, direction: outbound ? "outbound" : "inbound",
            subId: slot == 0 ? 71 : 37, slotIndex: slot, simLabel: "SIM\(slot + 1)",
            peerNumber: peer, body: body, deliveryStatus: .delivered,
            extractedOtp: outbound ? nil : OtpExtractor.extract(from: body),
            timestampMs: timestamp, isRead: read
        )
    }

    @Test("A historical match previews its own text, OTP and slot while the reply uses the latest SIM")
    func historicalMatch() throws {
        let past = message("past", "+86 138-0013-8000", "【测试】请使用以下验证码：192837。", at: 1)
        let latest = message("latest", "13800138000", "好的", at: 2, slot: 1, outbound: true)
        let index = SMSThreadIndex(messages: [latest, past]) { _ in nil }
        #expect(index.messages(for: "0086 13800138000") == [past, latest])
        #expect(index.messages(for: "10086").isEmpty)
        #expect(index.threads.count == 1)
        let thread = try #require(index.threads.first)
        #expect(thread.unreadCount == 1)
        #expect(thread.latestOtp == nil)
        #expect(thread.previewMessage == latest)
        #expect(thread.matchedMessage == nil)

        let hit = try #require(index.search(" 192837 ").first)
        #expect(hit.previewBody.contains("192837"))
        #expect(hit.previewMessage.slotIndex == 0)
        #expect(hit.previewMessage.extractedOtp == "192837")
        #expect(hit.matchedMessage?.msgId == "past")
        #expect(hit.latestSubId == 37)
        #expect(index.search("  \n") == [thread])
        #expect(index.search("", codesOnly: true).first?.matchedMessage == past)
        #expect(index.search("13800138000", codesOnly: true).first?.previewMessage == past)
        #expect(index.search("好的", codesOnly: true).isEmpty)
    }

    @Test("Names and formatted numbers match a conversation without turning mixed text into phone digits")
    func contactsAndNumbers() {
        let index = SMSThreadIndex(messages: [
            message("1", "15512345678", "取件", at: 1, read: true),
            message("2", "10010", "5G 套餐", at: 2)
        ]) { $0 == "15512345678" ? "Zoë 张" : nil }
        for query in ["张", "zoe", "+86 (155) 1234-5678", "1234 5678"] {
            let results = index.search(query)
            #expect(results.map(\.peerNumber) == ["15512345678"])
            #expect(results.first?.unreadCount == 0)
            #expect(results.first?.matchedMessage == nil)
        }
        #expect(index.search("5g").map(\.peerNumber) == ["10010"])
        #expect(index.search("发票").isEmpty)
    }

    @Test("One result per conversation, ordered by the newest match with a stable peer tie-break")
    func latestHitAndExcerpt() throws {
        let longBody = String(repeating: "🧑‍💻", count: 25) + "\n\n快递已签收"
        let index = SMSThreadIndex(messages: [
            message("a", "10086", "快递", at: 1),
            message("b", "10086", longBody, at: 2),
            message("c", "10010", "快递", at: 2),
            message("d", "10000", "快递", at: 3),
            message("e", "10086", "收到", at: 4)
        ]) { _ in nil }
        #expect(index.threads.map(\.peerNumber) == ["10086", "10000", "10010"])
        let results = index.search("快递")
        #expect(results.compactMap { $0.matchedMessage?.msgId } == ["d", "c", "b"])
        let excerpt = try #require(results.last?.previewBody)
        #expect(excerpt.hasPrefix("…"))
        #expect(!excerpt.contains("\n"))
        #expect(excerpt.contains("快递已签收"))
    }

    @Test("Equal timestamps keep insertion order and retained history beyond 1000 messages is searchable")
    func storedHistory() {
        let store = LocalBridgeStore(customPath: ":memory:")
        for i in 0...1000 {
            store.insertOutboundSMS(
                msgId: "msg-\(1000 - i)", subId: 17, slotIndex: 1, simLabel: "SIM2",
                recipient: "10086", body: i == 0 ? "原始记录" : "后续记录", timestampMs: 123
            )
        }
        let index = SMSThreadIndex(messages: store.loadAllMessages()) { _ in nil }
        #expect(index.search("原始").first?.matchedMessage?.msgId == "msg-1000")
        #expect(index.threads.first?.latestMessage.msgId == "msg-0")
        #expect(store.loadAllMessages(limit: 2).map(\.msgId) == ["msg-1", "msg-0"])
    }

    @Test("Mark unread applies only to the latest inbound SMS, even after an outgoing reply")
    func markUnread() {
        let store = LocalBridgeStore(customPath: ":memory:")
        let peer = "13800138000"
        for (id, time) in [("first", 2), ("latest", 2), ("late-arrival", 1)] {
            store.upsertInboundSMS(msgId: id, subId: 21, slotIndex: 0, simLabel: "SIM1",
                                   sender: peer, body: id, timestampMs: Int64(time))
        }
        for recipient in [peer, "10086"] {
            store.insertOutboundSMS(msgId: "out-\(recipient)", subId: 32, slotIndex: 1, simLabel: "SIM2",
                                    recipient: recipient, body: "确认", timestampMs: 3)
        }
        store.markAllInboundRead()
        let index = SMSThreadIndex(messages: store.loadAllMessages()) { _ in nil }
        #expect(index.threads.filter(\.hasInbound).map(\.peerNumber) == [peer])
        store.markConversationUnread(peerNumber: "10086")
        #expect(store.unreadInboundCount() == 0)
        store.markConversationUnread(peerNumber: "+86 138-0013-8000")
        store.markConversationUnread(peerNumber: peer)
        #expect(store.unreadInboundCount() == 1)
        #expect(store.loadAllMessages().filter { !$0.isRead }.map(\.msgId) == ["latest"])
        store.markConversationRead(peerNumber: peer)
        #expect(store.unreadInboundCount() == 0)
    }

    @Test("An outbound message is accepted only after successful SQLite preparation and insertion")
    func outboundWriteResult() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("sms.sqlite").path
        let store = LocalBridgeStore(customPath: path)
        func insert(_ id: String) -> Bool {
            store.insertOutboundSMS(msgId: id, subId: 37, slotIndex: 1, simLabel: "SIM2",
                                    recipient: "10010", body: "查询", timestampMs: 1)
        }
        #expect(insert("ok"))
        var db: OpaquePointer?
        try #require(sqlite3_open(path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let reject = """
        CREATE TRIGGER reject_sms BEFORE INSERT ON local_sms
        BEGIN SELECT RAISE(ABORT, 'simulated write error'); END;
        """
        try #require(sqlite3_exec(db, reject, nil, nil, nil) == SQLITE_OK)
        #expect(!insert("step-failure"))
        #expect(store.loadQueuedOutboundSMS().map(\.msgId) == ["ok"])
        try #require(sqlite3_exec(db, "DROP TABLE local_sms", nil, nil, nil) == SQLITE_OK)
        #expect(!insert("prepare-failure"))
    }
}
