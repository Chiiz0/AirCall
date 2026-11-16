import Foundation
import SQLite3

private let SQLITE_TRANSIENT_CB = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public struct StoredSMSItem: Identifiable, Hashable, Sendable {
    public var id: String { msgId }
    public let msgId: String
    public let direction: String // "inbound" | "outbound"
    public let subId: Int32
    public let slotIndex: Int32
    public let simLabel: String
    public let peerNumber: String
    public let body: String
    public var deliveryStatus: SmsDeliveryStatusWire
    public let extractedOtp: String?
    public let timestampMs: Int64
    public var isRead: Bool

    public init(
        msgId: String,
        direction: String,
        subId: Int32,
        slotIndex: Int32,
        simLabel: String,
        peerNumber: String,
        body: String,
        deliveryStatus: SmsDeliveryStatusWire,
        extractedOtp: String?,
        timestampMs: Int64,
        isRead: Bool
    ) {
        self.msgId = msgId
        self.direction = direction
        self.subId = subId
        self.slotIndex = slotIndex
        self.simLabel = simLabel
        self.peerNumber = peerNumber
        self.body = body
        self.deliveryStatus = deliveryStatus
        self.extractedOtp = extractedOtp
        self.timestampMs = timestampMs
        self.isRead = isRead
    }
}

/// Shared App Group SQLite3 (WAL mode) database accessed safely by both `CellBridgeApp` and `NotificationServiceExt`.
public final class LocalBridgeStore: @unchecked Sendable {
    public static let shared = LocalBridgeStore()

    private let lock = NSLock()
    private var db: OpaquePointer?

    public init(customPath: String? = nil) {
        let path = customPath ?? Self.resolveDatabasePath()
        openAndMigrate(at: path)
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    private static func resolveDatabasePath() -> String {
        if let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: SharedKeychain.appGroupIdentifier) {
            return groupURL.appendingPathComponent("cellbridge_ios.sqlite").path
        }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return docs.appendingPathComponent("cellbridge_ios.sqlite").path
    }

    private func openAndMigrate(at path: String) {
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        if sqlite3_open_v2(path, &db, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) != SQLITE_OK {
            return
        }

        execSQL("PRAGMA journal_mode = WAL;")
        execSQL("PRAGMA synchronous = NORMAL;")
        execSQL("PRAGMA busy_timeout = 5000;")

        execSQL("""
        CREATE TABLE IF NOT EXISTS local_sms (
            msg_id TEXT PRIMARY KEY,
            direction TEXT NOT NULL,
            sub_id INTEGER NOT NULL,
            slot_index INTEGER NOT NULL,
            sim_label TEXT NOT NULL,
            peer_number TEXT NOT NULL,
            body TEXT NOT NULL,
            delivery_status TEXT NOT NULL,
            extracted_otp TEXT,
            timestamp_ms INTEGER NOT NULL,
            is_read INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX IF NOT EXISTS idx_local_sms_ts ON local_sms(timestamp_ms DESC);
        CREATE INDEX IF NOT EXISTS idx_local_sms_peer ON local_sms(peer_number, timestamp_ms ASC);
        """)
    }

    private func execSQL(_ sql: String) {
        guard let db else { return }
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    public func upsertInboundSMS(
        msgId: String,
        subId: Int32,
        slotIndex: Int32,
        simLabel: String,
        sender: String,
        body: String,
        timestampMs: Int64
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }

        let otp = OtpExtractor.extract(from: body)
        let sql = """
        INSERT OR IGNORE INTO local_sms (
            msg_id, direction, sub_id, slot_index, sim_label, peer_number,
            body, delivery_status, extracted_otp, timestamp_ms, is_read
        ) VALUES (?, 'inbound', ?, ?, ?, ?, ?, ?, ?, ?, 0);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, msgId, -1, SQLITE_TRANSIENT_CB)
        sqlite3_bind_int(stmt, 2, subId)
        sqlite3_bind_int(stmt, 3, slotIndex)
        sqlite3_bind_text(stmt, 4, simLabel, -1, SQLITE_TRANSIENT_CB)
        sqlite3_bind_text(stmt, 5, sender, -1, SQLITE_TRANSIENT_CB)
        sqlite3_bind_text(stmt, 6, body, -1, SQLITE_TRANSIENT_CB)
        sqlite3_bind_text(stmt, 7, SmsDeliveryStatusWire.delivered.rawValue, -1, SQLITE_TRANSIENT_CB)
        if let otp {
            sqlite3_bind_text(stmt, 8, otp, -1, SQLITE_TRANSIENT_CB)
        } else {
            sqlite3_bind_null(stmt, 8)
        }
        sqlite3_bind_int64(stmt, 9, timestampMs)
        sqlite3_step(stmt)
    }

    public func insertOutboundSMS(
        msgId: String,
        subId: Int32,
        slotIndex: Int32,
        simLabel: String,
        recipient: String,
        body: String,
        timestampMs: Int64
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }

        let sql = """
        INSERT OR REPLACE INTO local_sms (
            msg_id, direction, sub_id, slot_index, sim_label, peer_number,
            body, delivery_status, extracted_otp, timestamp_ms, is_read
        ) VALUES (?, 'outbound', ?, ?, ?, ?, ?, ?, NULL, ?, 1);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, msgId, -1, SQLITE_TRANSIENT_CB)
        sqlite3_bind_int(stmt, 2, subId)
        sqlite3_bind_int(stmt, 3, slotIndex)
        sqlite3_bind_text(stmt, 4, simLabel, -1, SQLITE_TRANSIENT_CB)
        sqlite3_bind_text(stmt, 5, recipient, -1, SQLITE_TRANSIENT_CB)
        sqlite3_bind_text(stmt, 6, body, -1, SQLITE_TRANSIENT_CB)
        sqlite3_bind_text(stmt, 7, SmsDeliveryStatusWire.queued.rawValue, -1, SQLITE_TRANSIENT_CB)
        sqlite3_bind_int64(stmt, 8, timestampMs)
        sqlite3_step(stmt)
    }

    public func updateDeliveryStatus(msgId: String, status: SmsDeliveryStatusWire) {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }

        let sql = "UPDATE local_sms SET delivery_status = ? WHERE msg_id = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, status.rawValue, -1, SQLITE_TRANSIENT_CB)
        sqlite3_bind_text(stmt, 2, msgId, -1, SQLITE_TRANSIENT_CB)
        sqlite3_step(stmt)
    }

    public func markConversationRead(peerNumber: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }

        let sql = "UPDATE local_sms SET is_read = 1 WHERE peer_number = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, peerNumber, -1, SQLITE_TRANSIENT_CB)
        sqlite3_step(stmt)
    }

    public func loadAllMessages(limit: Int = 500) -> [StoredSMSItem] {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return [] }

        let sql = """
        SELECT msg_id, direction, sub_id, slot_index, sim_label, peer_number,
               body, delivery_status, extracted_otp, timestamp_ms, is_read
        FROM local_sms
        ORDER BY timestamp_ms ASC
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int(stmt, 1, Int32(limit))

        var items: [StoredSMSItem] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let msgId = colString(stmt, 0)
            let direction = colString(stmt, 1)
            let subId = sqlite3_column_int(stmt, 2)
            let slotIndex = sqlite3_column_int(stmt, 3)
            let simLabel = colString(stmt, 4)
            let peerNumber = colString(stmt, 5)
            let body = colString(stmt, 6)
            let statusRaw = colString(stmt, 7)
            let otp = sqlite3_column_type(stmt, 8) == SQLITE_NULL ? nil : colString(stmt, 8)
            let ts = sqlite3_column_int64(stmt, 9)
            let isRead = sqlite3_column_int(stmt, 10) != 0

            items.append(
                StoredSMSItem(
                    msgId: msgId,
                    direction: direction,
                    subId: subId,
                    slotIndex: slotIndex,
                    simLabel: simLabel,
                    peerNumber: peerNumber,
                    body: body,
                    deliveryStatus: SmsDeliveryStatusWire(rawValue: statusRaw) ?? .delivered,
                    extractedOtp: otp,
                    timestampMs: ts,
                    isRead: isRead
                )
            )
        }
        return items
    }

    public func latestMessageTimestampMs() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return 0 }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COALESCE(MAX(timestamp_ms), 0) FROM local_sms;", -1, &stmt, nil) == SQLITE_OK else {
            return 0
        }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int64(stmt, 0) : 0
    }

    private func colString(_ stmt: OpaquePointer?, _ index: Int32) -> String {
        guard let cStr = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: cStr)
    }
}
