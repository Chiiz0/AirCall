import Foundation
import SQLite3

private let SQLITE_TRANSIENT_CB = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Shared identifiers for the app and its notification extension.
enum SMSNotification {
    static let otp = "CELLBRIDGE_OTP_SMS"
    static let plain = "CELLBRIDGE_PLAIN_SMS"
    static let deleted = "CELLBRIDGE_DELETED_SMS"

    static func messageID(category: String, userInfo: [AnyHashable: Any]) -> String? {
        guard category == otp || category == plain || category == deleted,
              let id = userInfo["msg_id"] as? String, !id.isEmpty else { return nil }
        return id
    }
}

public struct StoredSMSItem: Identifiable, Hashable, Sendable {
    public var id: String { msgId }
    public let msgId: String
    public let direction: String // "inbound" | "outbound"
    public let subId: Int32
    public let slotIndex: Int32
    public let simLabel: String
    public let peerNumber: String
    /// The gateway's delivery address can include a prefix omitted from the thread key.
    public let recipient: String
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
        isRead: Bool,
        recipient: String? = nil
    ) {
        self.msgId = msgId
        self.direction = direction
        self.subId = subId
        self.slotIndex = slotIndex
        self.simLabel = simLabel
        self.peerNumber = peerNumber
        self.recipient = recipient ?? peerNumber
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
        execSQL("PRAGMA wal_autocheckpoint = 500;")
        execSQL("PRAGMA journal_size_limit = 4194304;")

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

        -- Remember only recent inbound UUIDs. Record them in the same transaction
        -- as the deletion so a late push or WebSocket replay cannot recreate unread SMS.
        CREATE TABLE IF NOT EXISTS deleted_sms_ids (msg_id TEXT PRIMARY KEY);
        CREATE TRIGGER IF NOT EXISTS remember_deleted_sms AFTER DELETE ON local_sms
        WHEN OLD.direction = 'inbound'
        BEGIN
            INSERT OR IGNORE INTO deleted_sms_ids(msg_id) VALUES(OLD.msg_id);
            DELETE FROM deleted_sms_ids WHERE rowid <= (SELECT MAX(rowid) FROM deleted_sms_ids) - 5000;
        END;

        CREATE TABLE IF NOT EXISTS local_calls (
            call_id TEXT PRIMARY KEY,
            direction TEXT NOT NULL,
            sub_id INTEGER NOT NULL,
            slot_index INTEGER NOT NULL,
            sim_label TEXT NOT NULL,
            remote_number TEXT NOT NULL,
            final_state TEXT NOT NULL,
            hangup_reason TEXT NOT NULL,
            started_at_ms INTEGER NOT NULL,
            answered_at_ms INTEGER NOT NULL,
            ended_at_ms INTEGER NOT NULL,
            intercept_rule TEXT NOT NULL DEFAULT '',
            intercept_detail TEXT NOT NULL DEFAULT ''
        );
        CREATE INDEX IF NOT EXISTS idx_local_calls_ts ON local_calls(started_at_ms DESC);

        CREATE TABLE IF NOT EXISTS local_call_quality (
            call_id TEXT NOT NULL,
            sampled_at_ms INTEGER NOT NULL,
            source TEXT NOT NULL,
            sample BLOB NOT NULL,
            UNIQUE(call_id, sampled_at_ms, source)
        );

        CREATE TABLE IF NOT EXISTS local_settings_kv (
            key TEXT PRIMARY KEY,
            json_value TEXT NOT NULL
        );
        """)
        execSQL("ALTER TABLE local_calls ADD COLUMN intercept_rule TEXT NOT NULL DEFAULT '';")
        execSQL("ALTER TABLE local_calls ADD COLUMN intercept_detail TEXT NOT NULL DEFAULT '';")
        execSQL("ALTER TABLE local_sms ADD COLUMN outbound_recipient TEXT;")
        // Old local hangups always wrote zero. Repair only the gateway's
        // unambiguous SIM2 tags, once, without consulting today's SIM list.
        let repair = """
        BEGIN IMMEDIATE;
        UPDATE local_calls SET slot_index = 1
        WHERE slot_index = 0 AND (
            sim_label IN ('SIM2', 'SIM2(eSIM)') OR sim_label GLOB 'SIM2 *' OR sim_label GLOB 'SIM2(eSIM) *'
        ) AND NOT EXISTS (SELECT 1 FROM local_settings_kv WHERE key = 'call_slot_repair_v1');
        INSERT OR IGNORE INTO local_settings_kv (key, json_value) VALUES ('call_slot_repair_v1', 'true');
        COMMIT;
        """
        if sqlite3_exec(db, repair, nil, nil, nil) != SQLITE_OK { execSQL("ROLLBACK;") }
    }

    private func execSQL(_ sql: String) {
        guard let db else { return }
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    @discardableResult
    public func upsertInboundSMS(
        msgId: String,
        subId: Int32,
        slotIndex: Int32,
        simLabel: String,
        sender: String,
        body: String,
        timestampMs: Int64,
        maxRows: Int = 5000
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let db, !msgId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }

        let normalizedPeer = PhoneNumberNormalizer.normalize(sender)
        let otp = OtpExtractor.extract(from: body)
        let sql = """
        INSERT INTO local_sms (
            msg_id, direction, sub_id, slot_index, sim_label, peer_number,
            body, delivery_status, extracted_otp, timestamp_ms, is_read
        ) SELECT ?, 'inbound', ?, ?, ?, ?, ?, ?, ?, ?, 0
        WHERE NOT EXISTS (SELECT 1 FROM deleted_sms_ids WHERE msg_id = ?1)
        ON CONFLICT(msg_id) DO NOTHING;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_bind_text(stmt, 1, msgId, -1, SQLITE_TRANSIENT_CB) == SQLITE_OK,
              sqlite3_bind_int(stmt, 2, subId) == SQLITE_OK,
              sqlite3_bind_int(stmt, 3, slotIndex) == SQLITE_OK,
              sqlite3_bind_text(stmt, 4, simLabel, -1, SQLITE_TRANSIENT_CB) == SQLITE_OK,
              sqlite3_bind_text(stmt, 5, normalizedPeer, -1, SQLITE_TRANSIENT_CB) == SQLITE_OK,
              sqlite3_bind_text(stmt, 6, body, -1, SQLITE_TRANSIENT_CB) == SQLITE_OK,
              sqlite3_bind_text(stmt, 7, SmsDeliveryStatusWire.delivered.rawValue, -1, SQLITE_TRANSIENT_CB) == SQLITE_OK,
              sqlite3_bind_text(stmt, 8, otp, -1, SQLITE_TRANSIENT_CB) == SQLITE_OK,
              sqlite3_bind_int64(stmt, 9, timestampMs) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_DONE else { return false }
        if sqlite3_changes(db) == 0 {
            // The extension may have stored this SMS first. A locally deleted
            // message was already received and can also be acknowledged.
            let existing = inboundStateLocked(msgId)
            return existing == .read || existing == .unread || existing == .deleted
        }
        pruneMessagesLocked(maxRows: maxRows)
        return true
    }

    enum InboundState { case unread, read, deleted, missing, unavailable }

    func inboundState(_ msgId: String) -> InboundState {
        lock.withLock { inboundStateLocked(msgId) }
    }

    private func inboundStateLocked(_ msgId: String) -> InboundState {
        guard let db else { return .unavailable }
        var stmt: OpaquePointer?
        let sql = """
        SELECT is_read FROM local_sms WHERE msg_id = ?1 AND direction = 'inbound'
        UNION ALL SELECT NULL FROM deleted_sms_ids WHERE msg_id = ?1 LIMIT 1;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return .unavailable }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_bind_text(stmt, 1, msgId, -1, SQLITE_TRANSIENT_CB) == SQLITE_OK else { return .unavailable }
        switch sqlite3_step(stmt) {
        case SQLITE_ROW:
            if sqlite3_column_type(stmt, 0) == SQLITE_NULL { return .deleted }
            return sqlite3_column_int(stmt, 0) == 0 ? .unread : .read
        case SQLITE_DONE: return .missing
        default: return .unavailable
        }
    }

    @discardableResult
    public func insertOutboundSMS(
        msgId: String,
        subId: Int32,
        slotIndex: Int32,
        simLabel: String,
        recipient: String,
        body: String,
        timestampMs: Int64,
        maxRows: Int = 5000
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return false }

        let normalizedPeer = PhoneNumberNormalizer.normalize(recipient)
        let address = SMSRouting.recipient(recipient)
        let sql = """
        INSERT OR REPLACE INTO local_sms (
            msg_id, direction, sub_id, slot_index, sim_label, peer_number,
            body, delivery_status, extracted_otp, timestamp_ms, is_read, outbound_recipient
        ) VALUES (?, 'outbound', ?, ?, ?, ?, ?, ?, NULL, ?, 1, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_bind_text(stmt, 1, msgId, -1, SQLITE_TRANSIENT_CB) == SQLITE_OK,
              sqlite3_bind_int(stmt, 2, subId) == SQLITE_OK,
              sqlite3_bind_int(stmt, 3, slotIndex) == SQLITE_OK,
              sqlite3_bind_text(stmt, 4, simLabel, -1, SQLITE_TRANSIENT_CB) == SQLITE_OK,
              sqlite3_bind_text(stmt, 5, normalizedPeer, -1, SQLITE_TRANSIENT_CB) == SQLITE_OK,
              sqlite3_bind_text(stmt, 6, body, -1, SQLITE_TRANSIENT_CB) == SQLITE_OK,
              sqlite3_bind_text(stmt, 7, SmsDeliveryStatusWire.queued.rawValue, -1, SQLITE_TRANSIENT_CB) == SQLITE_OK,
              sqlite3_bind_int64(stmt, 8, timestampMs) == SQLITE_OK,
              sqlite3_bind_text(stmt, 9, address == normalizedPeer ? nil : address, -1, SQLITE_TRANSIENT_CB) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_DONE, sqlite3_changes(db) == 1 else { return false }

        pruneMessagesLocked(maxRows: maxRows)
        return true
    }

    /// Bounds `local_sms` growth so `NotificationServiceExt` stays well inside Apple's 24MB Jetsam limit,
    /// while never evicting unread inbound messages or unsent queued outbound messages.
    private func pruneMessagesLocked(maxRows: Int) {
        guard let db, maxRows > 0 else { return }
        var checkStmt: OpaquePointer?
        let checkSQL = "SELECT 1 FROM local_sms LIMIT 1 OFFSET ?;"
        guard sqlite3_prepare_v2(db, checkSQL, -1, &checkStmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_int(checkStmt, 1, Int32(maxRows))
        let exceedsLimit = sqlite3_step(checkStmt) == SQLITE_ROW
        sqlite3_finalize(checkStmt)
        guard exceedsLimit else { return }

        let pruneSQL = """
        DELETE FROM local_sms
        WHERE is_read != 0
          AND delivery_status != '\(SmsDeliveryStatusWire.queued.rawValue)'
          AND msg_id NOT IN (
              SELECT msg_id FROM local_sms ORDER BY timestamp_ms DESC, rowid DESC LIMIT \(maxRows)
          );
        """
        execSQL(pruneSQL)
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

    // Capture exactly the affected inbound IDs in the same statement as the
    // mutation. A later SMS from the same sender must retain its notification.
    private func changeMessagesLocked(_ sql: String, _ values: [String] = []) -> Set<String> {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        let query = sql + " RETURNING msg_id, direction;"
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        for (index, value) in values.enumerated() {
            guard sqlite3_bind_text(stmt, Int32(index + 1), value, -1, SQLITE_TRANSIENT_CB) == SQLITE_OK else { return [] }
        }
        var ids = Set<String>()
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW:
                if colString(stmt, 1) == "inbound" { ids.insert(colString(stmt, 0)) }
            case SQLITE_DONE: return ids
            default: return []
            }
        }
    }

    @discardableResult
    public func markConversationRead(peerNumber: String) -> Set<String> {
        lock.withLock {
            changeMessagesLocked(
                "UPDATE local_sms SET is_read = 1 WHERE direction = 'inbound' AND is_read = 0 AND peer_number IN (?, ?)",
                [peerNumber, PhoneNumberNormalizer.normalize(peerNumber)]
            )
        }
    }

    public func markConversationUnread(peerNumber: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }

        let sql = """
        UPDATE local_sms SET is_read = 0 WHERE rowid = (
            SELECT rowid FROM local_sms
            WHERE direction = 'inbound' AND peer_number IN (?, ?)
            ORDER BY timestamp_ms DESC, rowid DESC LIMIT 1
        );
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, peerNumber, -1, SQLITE_TRANSIENT_CB)
        sqlite3_bind_text(stmt, 2, PhoneNumberNormalizer.normalize(peerNumber), -1, SQLITE_TRANSIENT_CB)
        sqlite3_step(stmt)
    }

    @discardableResult
    public func markAllInboundRead() -> Set<String> {
        lock.withLock {
            changeMessagesLocked("UPDATE local_sms SET is_read = 1 WHERE direction = 'inbound' AND is_read = 0")
        }
    }

    public func unreadInboundCount() -> Int {
        unreadInboundCountIfAvailable() ?? 0
    }

    /// A failed read must leave the system badge unchanged. A real zero clears it.
    func unreadInboundCountIfAvailable() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return nil }

        var stmt: OpaquePointer?
        let sql = "SELECT COUNT(*) FROM local_sms WHERE direction = 'inbound' AND is_read = 0;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : nil
    }

    @discardableResult
    public func deleteConversation(peerNumber: String) -> Set<String> {
        lock.withLock {
            changeMessagesLocked("DELETE FROM local_sms WHERE peer_number IN (?, ?)",
                                 [peerNumber, PhoneNumberNormalizer.normalize(peerNumber)])
        }
    }

    @discardableResult
    public func deleteMessage(msgId: String) -> Set<String> {
        lock.withLock { changeMessagesLocked("DELETE FROM local_sms WHERE msg_id = ?", [msgId]) }
    }

    public func upsertCallLogs(_ entries: [CallLogEntryWire], maxRows: Int = 500, localEnd: Bool = false) {
        guard !entries.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }

        // A local hangup can arrive after the relay snapshot. Let it fill gaps,
        // but keep any confirmed relay line. The legacy schema is NOT NULL, so
        // use -1 for unresolved IDs and slots (zero is a real slot).
        let sql = """
        INSERT INTO local_calls (
            call_id, direction, sub_id, slot_index, sim_label, remote_number,
            final_state, hangup_reason, started_at_ms, answered_at_ms, ended_at_ms,
            intercept_rule, intercept_detail
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(call_id) DO UPDATE SET
            direction = excluded.direction,
            sub_id = CASE WHEN excluded.sub_id < 0 OR (?14 AND sub_id >= 0) THEN sub_id ELSE excluded.sub_id END,
            slot_index = CASE WHEN excluded.slot_index < 0 OR (?14 AND slot_index >= 0) THEN slot_index ELSE excluded.slot_index END,
            sim_label = CASE WHEN excluded.sim_label = '' OR (?14 AND sim_label != '') THEN sim_label ELSE excluded.sim_label END,
            remote_number = excluded.remote_number, final_state = excluded.final_state,
            hangup_reason = excluded.hangup_reason, started_at_ms = excluded.started_at_ms,
            answered_at_ms = excluded.answered_at_ms, ended_at_ms = excluded.ended_at_ms,
            intercept_rule = excluded.intercept_rule, intercept_detail = excluded.intercept_detail;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }

        for entry in entries where !entry.call_id.isEmpty {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, entry.call_id, -1, SQLITE_TRANSIENT_CB)
            sqlite3_bind_text(stmt, 2, entry.direction ?? "inbound", -1, SQLITE_TRANSIENT_CB)
            let line = CallLineIdentity(subID: entry.sub_id, slotIndex: entry.slot_index, label: entry.sim_label)
            sqlite3_bind_int(stmt, 3, line.subID ?? -1)
            sqlite3_bind_int(stmt, 4, line.slotIndex ?? -1)
            sqlite3_bind_text(stmt, 5, line.label ?? "", -1, SQLITE_TRANSIENT_CB)
            sqlite3_bind_text(stmt, 6, entry.remote_number ?? "未知号码", -1, SQLITE_TRANSIENT_CB)
            sqlite3_bind_text(stmt, 7, (entry.final_state ?? .ended).rawValue, -1, SQLITE_TRANSIENT_CB)
            sqlite3_bind_text(stmt, 8, (entry.hangup_reason ?? .unspecified).rawValue, -1, SQLITE_TRANSIENT_CB)
            sqlite3_bind_int64(stmt, 9, entry.started_at_ms?.value ?? 0)
            sqlite3_bind_int64(stmt, 10, entry.answered_at_ms?.value ?? 0)
            sqlite3_bind_int64(stmt, 11, entry.ended_at_ms?.value ?? 0)
            sqlite3_bind_text(stmt, 12, entry.intercept_rule ?? "", -1, SQLITE_TRANSIENT_CB)
            sqlite3_bind_text(stmt, 13, entry.intercept_detail ?? "", -1, SQLITE_TRANSIENT_CB)
            sqlite3_bind_int(stmt, 14, localEnd ? 1 : 0)
            sqlite3_step(stmt)
        }

        if maxRows > 0 {
            let pruneSQL = """
            DELETE FROM local_call_quality WHERE call_id IN (
                SELECT call_id FROM local_calls ORDER BY started_at_ms DESC, call_id LIMIT -1 OFFSET \(maxRows)
            );
            DELETE FROM local_calls WHERE call_id NOT IN (
                SELECT call_id FROM local_calls ORDER BY started_at_ms DESC, call_id LIMIT \(maxRows)
            );
            """
            execSQL(pruneSQL)
        }
    }

    /// Use the rowid index for pruning, even before a call log arrives.
    public func saveCallQuality(_ sample: CallQuality, maxRows: Int = 72_000) {
        guard !sample.call_id.isEmpty, sample.call_id.utf8.count <= 256, !sample.call_id.utf8.contains(0),
              let time = sample.sampled_at_ms, time > 0, maxRows > 0,
              CallQuality.sources.contains(sample.source) else { return }
        var safe = sample
        safe.transport = CallQuality.safeTransport(sample.transport)
        safe.phase = sample.phase.flatMap(CallQualityPhase.init(rawValue:))?.rawValue
        guard let data = try? JSONEncoder().encode(safe) else { return }
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }
        let sql = """
        INSERT INTO local_call_quality (call_id, sampled_at_ms, source, sample)
        VALUES (?, ?, ?, ?)
        ON CONFLICT(call_id, sampled_at_ms, source) DO UPDATE SET sample = excluded.sample;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, sample.call_id, -1, SQLITE_TRANSIENT_CB)
        sqlite3_bind_int64(stmt, 2, time)
        sqlite3_bind_text(stmt, 3, sample.source, -1, SQLITE_TRANSIENT_CB)
        _ = data.withUnsafeBytes { sqlite3_bind_blob(stmt, 4, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT_CB) }
        guard sqlite3_step(stmt) == SQLITE_DONE else { return }
        execSQL("""
        DELETE FROM local_call_quality WHERE rowid <=
            (SELECT MAX(rowid) FROM local_call_quality) - \(maxRows);
        """)
    }

    public func callQualityHistory(callID: String, since: Int64 = 0) -> [CallQuality] {
        guard !callID.isEmpty, !callID.utf8.contains(0) else { return [] }
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return [] }
        let sql = """
        SELECT sample FROM local_call_quality
        WHERE call_id = ? AND sampled_at_ms >= ? ORDER BY sampled_at_ms, source;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, callID, -1, SQLITE_TRANSIENT_CB)
        sqlite3_bind_int64(stmt, 2, since)
        let decoder = JSONDecoder()
        var history: [CallQuality] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let bytes = sqlite3_column_blob(stmt, 0) else { continue }
            let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0)))
            if let sample = try? decoder.decode(CallQuality.self, from: data), sample.call_id == callID {
                history.append(sample)
            }
        }
        return history
    }

    #if DEBUG
    /// Explicit local Xcode diagnostics only. Query telemetry, never the SMS or call log tables.
    func printRecentQuality() {
        let ids: [String] = lock.withLock {
            guard let db else { return [] }
            let sql = "SELECT call_id FROM local_call_quality GROUP BY call_id ORDER BY MAX(rowid) DESC LIMIT 2"
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
            defer { sqlite3_finalize(statement) }
            var result: [String] = []
            while sqlite3_step(statement) == SQLITE_ROW { result.append(colString(statement, 0)) }
            return result
        }
        let encoder = JSONEncoder()
        for (index, id) in ids.enumerated() {
            for var row in callQualityHistory(callID: id).suffix(600) {
                row.call_id = String(index)
                row.transport = CallQuality.safeTransport(row.transport)
                if let data = try? encoder.encode(row) {
                    print("AirCallQuality " + String(decoding: data, as: UTF8.self))
                }
            }
        }
        print("AirCallQuality End")
    }
    #endif

    public func loadRecentCalls(limit: Int = 150) -> [CallLogEntryWire] {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return [] }

        let sql = """
        SELECT call_id, direction, sub_id, slot_index, sim_label, remote_number,
               final_state, hangup_reason, started_at_ms, answered_at_ms, ended_at_ms,
               intercept_rule, intercept_detail
        FROM local_calls
        ORDER BY started_at_ms DESC
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int(stmt, 1, Int32(limit))

        var out: [CallLogEntryWire] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let ruleStr = colString(stmt, 11)
            let detailStr = colString(stmt, 12)
            let line = CallLineIdentity(subID: sqlite3_column_int(stmt, 2),
                                        slotIndex: sqlite3_column_int(stmt, 3), label: colString(stmt, 4))
            out.append(
                CallLogEntryWire(
                    call_id: colString(stmt, 0),
                    direction: colString(stmt, 1),
                    sub_id: line.subID,
                    slot_index: line.slotIndex,
                    sim_label: line.label,
                    remote_number: colString(stmt, 5),
                    final_state: CallStateWire(rawValue: colString(stmt, 6)) ?? .ended,
                    hangup_reason: HangupReasonWire(rawValue: colString(stmt, 7)) ?? .unspecified,
                    started_at_ms: ProtoInt64(sqlite3_column_int64(stmt, 8)),
                    answered_at_ms: ProtoInt64(sqlite3_column_int64(stmt, 9)),
                    ended_at_ms: ProtoInt64(sqlite3_column_int64(stmt, 10)),
                    intercept_rule: ruleStr.isEmpty ? nil : ruleStr,
                    intercept_detail: detailStr.isEmpty ? nil : detailStr
                )
            )
        }
        return out
    }

    public func saveCallShieldPolicy(_ policy: CallShieldPolicyWire) {
        guard let data = try? JSONEncoder().encode(policy),
              let json = String(data: data, encoding: .utf8) else { return }
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }

        let sql = "INSERT OR REPLACE INTO local_settings_kv (key, json_value) VALUES ('call_shield_policy', ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, json, -1, SQLITE_TRANSIENT_CB)
        sqlite3_step(stmt)
    }

    public func loadCallShieldPolicy() -> CallShieldPolicyWire {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return .defaultPolicy() }

        let sql = "SELECT json_value FROM local_settings_kv WHERE key = 'call_shield_policy' LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return .defaultPolicy() }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return .defaultPolicy() }
        let raw = colString(stmt, 0)
        if let decoded = try? JSONDecoder().decode(CallShieldPolicyWire.self, from: Data(raw.utf8)) {
            return decoded
        }
        return .defaultPolicy()
    }

    // Pruning already bounds ordinary history. Include all retained unread
    // messages by default, even if they fall outside the latest 5,000 rows.
    public func loadAllMessages(limit: Int? = nil) -> [StoredSMSItem] {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return [] }

        // Keep equal timestamps in insertion order, including at the window boundary.
        let sql = """
        SELECT msg_id, direction, sub_id, slot_index, sim_label, peer_number,
               body, delivery_status, extracted_otp, timestamp_ms, is_read, outbound_recipient
        FROM local_sms
        ORDER BY timestamp_ms DESC, rowid DESC
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int(stmt, 1, Int32(clamping: limit ?? -1))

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
                    isRead: isRead,
                    recipient: sqlite3_column_type(stmt, 11) == SQLITE_NULL ? nil : colString(stmt, 11)
                )
            )
        }
        return items.reversed()
    }

    /// Returns outbound SMS messages still in `SMS_DELIVERY_STATUS_QUEUED` so they can be re-flushed on reconnect.
    public func loadQueuedOutboundSMS(limit: Int = 50) -> [StoredSMSItem] {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return [] }

        let sql = """
        SELECT msg_id, direction, sub_id, slot_index, sim_label, peer_number,
               body, delivery_status, extracted_otp, timestamp_ms, is_read, outbound_recipient
        FROM local_sms
        WHERE direction = 'outbound' AND delivery_status = ?
        ORDER BY timestamp_ms ASC
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_text(stmt, 1, SmsDeliveryStatusWire.queued.rawValue, -1, SQLITE_TRANSIENT_CB)
        sqlite3_bind_int(stmt, 2, Int32(limit))

        var items: [StoredSMSItem] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            items.append(
                StoredSMSItem(
                    msgId: colString(stmt, 0),
                    direction: colString(stmt, 1),
                    subId: sqlite3_column_int(stmt, 2),
                    slotIndex: sqlite3_column_int(stmt, 3),
                    simLabel: colString(stmt, 4),
                    peerNumber: colString(stmt, 5),
                    body: colString(stmt, 6),
                    deliveryStatus: SmsDeliveryStatusWire(rawValue: colString(stmt, 7)) ?? .queued,
                    extractedOtp: nil,
                    timestampMs: sqlite3_column_int64(stmt, 9),
                    isRead: true,
                    recipient: sqlite3_column_type(stmt, 11) == SQLITE_NULL ? nil : colString(stmt, 11)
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

    /// Wipes all locally cached SMS threads and call history and scrubs residual WAL / freelist pages on disk.
    @discardableResult
    public func clearAllLocalData() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        guard db != nil else { return [] }
        let removed = changeMessagesLocked("DELETE FROM local_sms")
        execSQL("DELETE FROM deleted_sms_ids; DELETE FROM local_calls; DELETE FROM local_call_quality; DELETE FROM local_settings_kv;")
        execSQL("PRAGMA wal_checkpoint(TRUNCATE);")
        execSQL("VACUUM;")
        execSQL("PRAGMA wal_checkpoint(TRUNCATE);")
        return removed
    }

    private func colString(_ stmt: OpaquePointer?, _ index: Int32) -> String {
        guard let cStr = sqlite3_column_text(stmt, index) else { return "" }
        return String(cString: cStr)
    }
}
