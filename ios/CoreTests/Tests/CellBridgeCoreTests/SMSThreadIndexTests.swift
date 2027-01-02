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

    @Test("Only persisted inbound SMS can be acknowledged, including an APNs and WebSocket replay")
    func inboundWriteResult() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("sms.sqlite").path
        let store = LocalBridgeStore(customPath: path)
        let other = LocalBridgeStore(customPath: path)
        func insert(_ target: LocalBridgeStore, _ id: String) -> Bool {
            target.upsertInboundSMS(msgId: id, subId: 21, slotIndex: 0, simLabel: "SIM1",
                                    sender: "10086", body: "测试", timestampMs: 42)
        }
        #expect(!insert(store, " "))
        #expect(insert(other, "same"))
        #expect(insert(store, "same"))
        #expect(store.inboundState("same") == .unread)
        #expect(store.unreadInboundCount() == 1)
        #expect(store.markConversationRead(peerNumber: "10086") == ["same"])
        #expect(insert(other, "same"))
        #expect(other.inboundState("same") == .read)
        #expect(other.unreadInboundCount() == 0)
        store.insertOutboundSMS(msgId: "out", subId: 21, slotIndex: 0, simLabel: "SIM1",
                                recipient: "10086", body: "回复", timestampMs: 43)
        #expect(!insert(other, "out"))

        var db: OpaquePointer?
        try #require(sqlite3_open(path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let reject = """
        CREATE TRIGGER reject_sms BEFORE INSERT ON local_sms
        BEGIN SELECT RAISE(ABORT, 'simulated write error'); END;
        """
        try #require(sqlite3_exec(db, reject, nil, nil, nil) == SQLITE_OK)
        #expect(!insert(store, "failed"))
        #expect(store.inboundState("failed") == .missing)
        try #require(sqlite3_exec(db, "DROP TABLE local_sms", nil, nil, nil) == SQLITE_OK)
        #expect(!insert(store, "failed"))
        #expect(store.inboundState("same") == .unavailable)
        #expect(store.unreadInboundCountIfAvailable() == nil)
        #expect(store.deleteMessage(msgId: "same").isEmpty)
    }

    @Test("App and notification extension reconcile badges across deletes and delayed replays")
    func badgeAcrossReplays() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("sms.sqlite").path
        let app = LocalBridgeStore(customPath: path)
        let push = LocalBridgeStore(customPath: path)
        func receive(_ store: LocalBridgeStore, _ id: String) -> Bool {
            store.upsertInboundSMS(msgId: id, subId: 21, slotIndex: 0, simLabel: "SIM1",
                                   sender: "10086", body: "测试", timestampMs: 42)
        }
        #expect(receive(push, "one"))
        #expect(receive(app, "two"))
        #expect(app.unreadInboundCountIfAvailable() == 2)
        #expect(app.deleteMessage(msgId: "one") == ["one"])
        #expect(receive(app, "one"))
        #expect(push.inboundState("one") == .deleted)
        #expect(push.unreadInboundCountIfAvailable() == 1)
        #expect(app.deleteConversation(peerNumber: "10086") == ["two"])
        #expect(receive(push, "two"))
        #expect(app.loadAllMessages().isEmpty)
        #expect(push.unreadInboundCountIfAvailable() == 0)
        #expect(receive(push, "new"))
        #expect(app.unreadInboundCountIfAvailable() == 1)
        #expect(app.clearAllLocalData() == ["new"])
        #expect(push.inboundState("one") == .missing)
        #expect(push.inboundState("new") == .missing)
        #expect(push.unreadInboundCountIfAvailable() == 0)
    }

    @Test("Notification cleanup uses exact inbound IDs and never matches a sender or a system alert")
    func notificationTargets() {
        let store = LocalBridgeStore(customPath: ":memory:")
        func receive(_ id: String, _ sender: String) {
            store.upsertInboundSMS(msgId: id, subId: 21, slotIndex: 0, simLabel: "SIM1",
                                   sender: sender, body: "测试", timestampMs: 1)
        }
        receive("first", "13800138000")
        receive("other", "10010")
        let read = store.markConversationRead(peerNumber: "+86 138-0013-8000")
        receive("later", "13800138000")
        #expect(read == ["first"])
        #expect(store.inboundState("later") == .unread)
        #expect(store.inboundState("other") == .unread)
        for category in [SMSNotification.plain, SMSNotification.otp] {
            #expect(SMSNotification.messageID(category: category, userInfo: ["msg_id": "first"]) == "first")
            #expect(SMSNotification.messageID(category: category, userInfo: ["sender": "13800138000"]) == nil)
        }
        #expect(SMSNotification.messageID(category: "system.alert", userInfo: ["msg_id": "first"]) == nil)
        #expect(store.markAllInboundRead() == ["later", "other"])
        store.markConversationUnread(peerNumber: "13800138000")
        #expect(store.inboundState("later") == .unread)
        #expect(store.deleteMessage(msgId: "first") == ["first"])
        #expect(store.deleteMessage(msgId: "first").isEmpty)
        #expect(store.inboundState("first") == .deleted)
        store.insertOutboundSMS(msgId: "out", subId: 21, slotIndex: 0, simLabel: "SIM1",
                                recipient: "13800138000", body: "回复", timestampMs: 2)
        #expect(store.deleteConversation(peerNumber: "13800138000") == ["later"])
        #expect(store.clearAllLocalData() == ["other"])
    }

    @Test("Default inbox includes retained unread SMS older than the newest 5000 rows")
    func retainedUnreadIsVisible() {
        let store = LocalBridgeStore(customPath: ":memory:")
        store.upsertInboundSMS(msgId: "old", subId: 1, slotIndex: 0, simLabel: "SIM1",
                               sender: "10010", body: "未读", timestampMs: 0)
        for i in 1...5000 {
            store.insertOutboundSMS(msgId: "out-\(i)", subId: 1, slotIndex: 0, simLabel: "SIM1",
                                    recipient: "10086", body: "回复", timestampMs: Int64(i),
                                    maxRows: i == 5000 ? 5000 : 0)
        }
        let inbox = SMSThreadIndex(messages: store.loadAllMessages()) { _ in nil }
        #expect(inbox.messages(for: "10010").first?.id == "old")
        #expect(inbox.threads.reduce(0) { $0 + $1.unreadCount } == store.unreadInboundCount())
        #expect(store.loadAllMessages(limit: 1).map(\.msgId) == ["out-5000"])
    }

    @Test("An existing outbox survives migration and keeps the exact contact address across launches")
    func migrateContactRecipients() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("sms.sqlite").path
        do {
            let store = LocalBridgeStore(customPath: path)
            try #require(store.insertOutboundSMS(msgId: "old", subId: 7, slotIndex: 0, simLabel: "SIM1",
                                                 recipient: "13912345678", body: "旧", timestampMs: 1))
        }
        do {
            var db: OpaquePointer?
            try #require(sqlite3_open(path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            try #require(sqlite3_exec(db, "ALTER TABLE local_sms DROP COLUMN outbound_recipient",
                                      nil, nil, nil) == SQLITE_OK)
        }
        do {
            let store = LocalBridgeStore(customPath: path)
            try #require(store.insertOutboundSMS(msgId: "new", subId: 12, slotIndex: 1, simLabel: "SIM2",
                                                 recipient: "0086 139 1234 5678", body: "新", timestampMs: 2))
        }
        let store = LocalBridgeStore(customPath: path)
        let queued = store.loadQueuedOutboundSMS()
        #expect(queued.map(\.recipient) == ["13912345678", "008613912345678"])
        #expect(queued.map(\.subId) == [7, 12])
        #expect(Set(store.loadAllMessages().map(\.peerNumber)) == ["13912345678"])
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
