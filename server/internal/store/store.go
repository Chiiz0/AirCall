package store

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
	"google.golang.org/protobuf/proto"
	_ "modernc.org/sqlite"
)

// PushRegistration holds persisted Apple PushKit & APNs token metadata for the paired iPhone.
type PushRegistration struct {
	DeviceID       string
	VoIPPushToken  string
	AlertPushToken string
	BundleID       string
	CallUIMode     string
	Sandbox        bool
	UpdatedAtMs    int64
}

// Store manages SQLite (WAL) persistence for SMS, call history, idempotency, and device telemetry.
type Store struct {
	db *sql.DB
	mu sync.Mutex
}

// Open initializes a SQLite database at dbPath in WAL mode and runs schema migrations.
func Open(dbPath string) (*Store, error) {
	if dbPath != ":memory:" && !strings.HasPrefix(dbPath, "file::memory:") {
		if err := os.MkdirAll(filepath.Dir(dbPath), 0o750); err != nil {
			return nil, fmt.Errorf("create db dir: %w", err)
		}
	}

	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		return nil, fmt.Errorf("open sqlite: %w", err)
	}
	// Single writer connection prevents SQLITE_BUSY contention under concurrent goroutines.
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)

	s := &Store{db: db}
	if err := s.initSchema(); err != nil {
		_ = db.Close()
		return nil, err
	}
	return s, nil
}

func (s *Store) initSchema() error {
	pragmas := []string{
		`PRAGMA journal_mode = WAL;`,
		`PRAGMA synchronous = NORMAL;`,
		`PRAGMA busy_timeout = 5000;`,
		`PRAGMA foreign_keys = ON;`,
	}
	for _, p := range pragmas {
		if _, err := s.db.Exec(p); err != nil {
			return fmt.Errorf("exec pragma %q: %w", p, err)
		}
	}

	schema := `
CREATE TABLE IF NOT EXISTS sms_messages (
	msg_id         TEXT PRIMARY KEY,
	dedup_key      TEXT NOT NULL UNIQUE,
	direction      TEXT NOT NULL, -- 'inbound' | 'outbound'
	sub_id         INTEGER NOT NULL,
	slot_index     INTEGER NOT NULL DEFAULT 0,
	sim_label      TEXT NOT NULL DEFAULT '',
	peer_number    TEXT NOT NULL,
	body           TEXT NOT NULL,
	is_flash       INTEGER NOT NULL DEFAULT 0,
	status         INTEGER NOT NULL DEFAULT 0,
	error_code     INTEGER NOT NULL DEFAULT 0,
	error_detail   TEXT NOT NULL DEFAULT '',
	acked_by_ios   INTEGER NOT NULL DEFAULT 0,
	sent_to_android INTEGER NOT NULL DEFAULT 0,
	timestamp_ms   INTEGER NOT NULL,
	updated_at_ms  INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_sms_unacked ON sms_messages(direction, acked_by_ios, timestamp_ms);
CREATE INDEX IF NOT EXISTS idx_sms_pending_android ON sms_messages(direction, sent_to_android, timestamp_ms);

CREATE TABLE IF NOT EXISTS call_logs (
	call_id        TEXT PRIMARY KEY,
	direction      TEXT NOT NULL, -- 'inbound' | 'outbound'
	sub_id         INTEGER NOT NULL,
	slot_index     INTEGER NOT NULL DEFAULT 0,
	sim_label      TEXT NOT NULL DEFAULT '',
	remote_number  TEXT NOT NULL,
	final_state    INTEGER NOT NULL,
	hangup_reason  INTEGER NOT NULL DEFAULT 0,
	started_at_ms  INTEGER NOT NULL,
	answered_at_ms INTEGER NOT NULL DEFAULT 0,
	ended_at_ms    INTEGER NOT NULL DEFAULT 0,
	updated_at_ms  INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_call_logs_started ON call_logs(started_at_ms DESC);

CREATE TABLE IF NOT EXISTS device_snapshots (
	id             INTEGER PRIMARY KEY CHECK (id = 1),
	proto_blob     BLOB NOT NULL,
	updated_at_ms  INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS push_registrations (
	device_id        TEXT PRIMARY KEY,
	voip_push_token  TEXT NOT NULL DEFAULT '',
	alert_push_token TEXT NOT NULL DEFAULT '',
	bundle_id        TEXT NOT NULL DEFAULT '',
	call_ui_mode     TEXT NOT NULL DEFAULT 'auto',
	sandbox          INTEGER NOT NULL DEFAULT 0,
	updated_at_ms    INTEGER NOT NULL
);
`
	if _, err := s.db.Exec(schema); err != nil {
		return fmt.Errorf("migrate schema: %w", err)
	}
	return nil
}

// Close cleanly closes the SQLite handle.
func (s *Store) Close() error {
	return s.db.Close()
}

func computeSMSDedupKey(direction, peerNumber, body string, tsMs int64) string {
	normPeer := strings.TrimSpace(peerNumber)
	windowBucket := tsMs / 5000 // 5-second idempotency window
	sum := sha256.Sum256([]byte(fmt.Sprintf("%s|%s|%s|%d", direction, normPeer, body, windowBucket)))
	return hex.EncodeToString(sum[:])
}

// SaveInboundSMS persists an inbound SMS idempotently.
// Returns inserted=false if msg_id or the 5-second [sender, body_hash, window] dedup key already exists.
func (s *Store) SaveInboundSMS(ctx context.Context, msg *bridgev1.SmsInbound) (inserted bool, canonical *bridgev1.SmsInbound, err error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	now := time.Now().UnixMilli()
	ts := msg.TimestampMs
	if ts == 0 {
		ts = now
	}
	dedupKey := computeSMSDedupKey("inbound", msg.Sender, msg.Body, ts)
	isFlash := 0
	if msg.IsFlashSms {
		isFlash = 1
	}

	res, err := s.db.ExecContext(ctx, `
INSERT OR IGNORE INTO sms_messages (
	msg_id, dedup_key, direction, sub_id, slot_index, sim_label,
	peer_number, body, is_flash, status, acked_by_ios, sent_to_android,
	timestamp_ms, updated_at_ms
) VALUES (?, ?, 'inbound', ?, ?, ?, ?, ?, ?, ?, 0, 1, ?, ?)`,
		msg.MsgId, dedupKey, msg.SubId, msg.SlotIndex, msg.SimLabel,
		msg.Sender, msg.Body, isFlash, int32(bridgev1.SmsDeliveryStatus_SMS_DELIVERY_STATUS_DELIVERED),
		ts, now,
	)
	if err != nil {
		return false, nil, fmt.Errorf("insert inbound sms: %w", err)
	}
	rows, _ := res.RowsAffected()
	if rows > 0 {
		cloned := proto.Clone(msg).(*bridgev1.SmsInbound)
		cloned.TimestampMs = ts
		return true, cloned, nil
	}

	// Fetch existing canonical record matching either msg_id or dedup_key.
	row := s.db.QueryRowContext(ctx, `
SELECT msg_id, sub_id, slot_index, sim_label, peer_number, body, is_flash, timestamp_ms
FROM sms_messages WHERE msg_id = ? OR dedup_key = ? LIMIT 1`, msg.MsgId, dedupKey)
	existing := &bridgev1.SmsInbound{}
	var flashInt int
	if err := row.Scan(
		&existing.MsgId, &existing.SubId, &existing.SlotIndex, &existing.SimLabel,
		&existing.Sender, &existing.Body, &flashInt, &existing.TimestampMs,
	); err != nil {
		return false, msg, nil
	}
	existing.IsFlashSms = flashInt != 0
	return false, existing, nil
}

// AckInboundSMS marks an inbound SMS as acknowledged by iOS.
func (s *Store) AckInboundSMS(ctx context.Context, msgID string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, err := s.db.ExecContext(ctx, `
UPDATE sms_messages SET acked_by_ios = 1, updated_at_ms = ? WHERE msg_id = ? AND direction = 'inbound'`,
		time.Now().UnixMilli(), msgID,
	)
	return err
}

// ListUnackedOrRecentInboundSMS returns inbound SMS that are either unacknowledged by iOS or newer than sinceMs.
func (s *Store) ListUnackedOrRecentInboundSMS(ctx context.Context, sinceMs int64, limit int) ([]*bridgev1.SmsInbound, error) {
	if limit <= 0 {
		limit = 200
	}
	rows, err := s.db.QueryContext(ctx, `
SELECT msg_id, sub_id, slot_index, sim_label, peer_number, body, is_flash, timestamp_ms
FROM sms_messages
WHERE direction = 'inbound' AND (acked_by_ios = 0 OR (timestamp_ms > ? AND ? > 0))
ORDER BY timestamp_ms ASC
LIMIT ?`, sinceMs, sinceMs, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var out []*bridgev1.SmsInbound
	for rows.Next() {
		item := &bridgev1.SmsInbound{}
		var flashInt int
		if err := rows.Scan(
			&item.MsgId, &item.SubId, &item.SlotIndex, &item.SimLabel,
			&item.Sender, &item.Body, &flashInt, &item.TimestampMs,
		); err != nil {
			return nil, err
		}
		item.IsFlashSms = flashInt != 0
		out = append(out, item)
	}
	return out, rows.Err()
}

// EnqueueOutboundSMS stores an outbound SMS initiated by iOS for guaranteed delivery to Android.
func (s *Store) EnqueueOutboundSMS(ctx context.Context, msg *bridgev1.SmsOutbound, dispatchedToAndroid bool) error {
	s.mu.Lock()
	defer s.mu.Unlock()

	now := time.Now().UnixMilli()
	sentFlag := 0
	if dispatchedToAndroid {
		sentFlag = 1
	}
	dedupKey := computeSMSDedupKey("outbound:"+msg.MsgId, msg.Recipient, msg.Body, now)
	_, err := s.db.ExecContext(ctx, `
INSERT OR IGNORE INTO sms_messages (
	msg_id, dedup_key, direction, sub_id, slot_index, sim_label,
	peer_number, body, is_flash, status, acked_by_ios, sent_to_android,
	timestamp_ms, updated_at_ms
) VALUES (?, ?, 'outbound', ?, 0, '', ?, ?, 0, ?, 1, ?, ?, ?)`,
		msg.MsgId, dedupKey, msg.SubId, msg.Recipient, msg.Body,
		int32(bridgev1.SmsDeliveryStatus_SMS_DELIVERY_STATUS_QUEUED),
		sentFlag, now, now,
	)
	return err
}

// MarkOutboundSMSSentToAndroid marks queued outbound messages as forwarded once Android connects.
func (s *Store) MarkOutboundSMSSentToAndroid(ctx context.Context, msgID string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, err := s.db.ExecContext(ctx, `
UPDATE sms_messages SET sent_to_android = 1, updated_at_ms = ? WHERE msg_id = ? AND direction = 'outbound'`,
		time.Now().UnixMilli(), msgID,
	)
	return err
}

// ListPendingOutboundSMS returns outbound SMS queued while Android was disconnected.
func (s *Store) ListPendingOutboundSMS(ctx context.Context, limit int) ([]*bridgev1.SmsOutbound, error) {
	if limit <= 0 {
		limit = 100
	}
	rows, err := s.db.QueryContext(ctx, `
SELECT msg_id, sub_id, peer_number, body
FROM sms_messages
WHERE direction = 'outbound' AND sent_to_android = 0
ORDER BY timestamp_ms ASC
LIMIT ?`, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var out []*bridgev1.SmsOutbound
	for rows.Next() {
		m := &bridgev1.SmsOutbound{}
		if err := rows.Scan(&m.MsgId, &m.SubId, &m.Recipient, &m.Body); err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

// UpdateOutboundSMSResult updates carrier submission/delivery status returned by Android.
func (s *Store) UpdateOutboundSMSResult(ctx context.Context, res *bridgev1.SmsSendResult) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, err := s.db.ExecContext(ctx, `
UPDATE sms_messages
SET status = ?, error_code = ?, error_detail = ?, sent_to_android = 1, updated_at_ms = ?
WHERE msg_id = ?`,
		int32(res.Status), res.ErrorCode, res.ErrorDetail, time.Now().UnixMilli(), res.MsgId,
	)
	return err
}

// UpsertCallLog inserts or updates a call lifecycle record.
func (s *Store) UpsertCallLog(ctx context.Context, entry *bridgev1.CallLogEntry) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	now := time.Now().UnixMilli()
	_, err := s.db.ExecContext(ctx, `
INSERT INTO call_logs (
	call_id, direction, sub_id, slot_index, sim_label, remote_number,
	final_state, hangup_reason, started_at_ms, answered_at_ms, ended_at_ms, updated_at_ms
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(call_id) DO UPDATE SET
	final_state = excluded.final_state,
	hangup_reason = CASE WHEN excluded.hangup_reason != 0 THEN excluded.hangup_reason ELSE call_logs.hangup_reason END,
	answered_at_ms = CASE WHEN excluded.answered_at_ms != 0 THEN excluded.answered_at_ms ELSE call_logs.answered_at_ms END,
	ended_at_ms = CASE WHEN excluded.ended_at_ms != 0 THEN excluded.ended_at_ms ELSE call_logs.ended_at_ms END,
	updated_at_ms = excluded.updated_at_ms`,
		entry.CallId, entry.Direction, entry.SubId, entry.SlotIndex, entry.SimLabel, entry.RemoteNumber,
		int32(entry.FinalState), int32(entry.HangupReason), entry.StartedAtMs, entry.AnsweredAtMs, entry.EndedAtMs, now,
	)
	return err
}

// ListRecentCalls returns call logs newer than sinceMs (or latest N if sinceMs == 0).
func (s *Store) ListRecentCalls(ctx context.Context, sinceMs int64, limit int) ([]*bridgev1.CallLogEntry, error) {
	if limit <= 0 {
		limit = 100
	}
	rows, err := s.db.QueryContext(ctx, `
SELECT call_id, direction, sub_id, slot_index, sim_label, remote_number,
       final_state, hangup_reason, started_at_ms, answered_at_ms, ended_at_ms
FROM call_logs
WHERE started_at_ms >= ?
ORDER BY started_at_ms DESC
LIMIT ?`, sinceMs, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var out []*bridgev1.CallLogEntry
	for rows.Next() {
		item := &bridgev1.CallLogEntry{}
		var stateInt, reasonInt int32
		if err := rows.Scan(
			&item.CallId, &item.Direction, &item.SubId, &item.SlotIndex, &item.SimLabel,
			&item.RemoteNumber, &stateInt, &reasonInt, &item.StartedAtMs, &item.AnsweredAtMs, &item.EndedAtMs,
		); err != nil {
			return nil, err
		}
		item.FinalState = bridgev1.CallState(stateInt)
		item.HangupReason = bridgev1.HangupReason(reasonInt)
		out = append(out, item)
	}
	return out, rows.Err()
}

// SaveDeviceStatus persists the latest Android dual-SIM and battery telemetry snapshot.
func (s *Store) SaveDeviceStatus(ctx context.Context, status *bridgev1.SimStatusSync) error {
	if status == nil {
		return nil
	}
	blob, err := proto.Marshal(status)
	if err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	_, err = s.db.ExecContext(ctx, `
INSERT INTO device_snapshots (id, proto_blob, updated_at_ms)
VALUES (1, ?, ?)
ON CONFLICT(id) DO UPDATE SET proto_blob = excluded.proto_blob, updated_at_ms = excluded.updated_at_ms`,
		blob, time.Now().UnixMilli(),
	)
	return err
}

// LoadLatestDeviceStatus returns the last persisted SimStatusSync snapshot or nil if none exists.
func (s *Store) LoadLatestDeviceStatus(ctx context.Context) (*bridgev1.SimStatusSync, error) {
	var blob []byte
	err := s.db.QueryRowContext(ctx, `SELECT proto_blob FROM device_snapshots WHERE id = 1`).Scan(&blob)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	st := &bridgev1.SimStatusSync{}
	if err := proto.Unmarshal(blob, st); err != nil {
		return nil, err
	}
	return st, nil
}

// UpsertPushRegistration saves iOS PushKit VoIP and APNs alert tokens.
func (s *Store) UpsertPushRegistration(ctx context.Context, reg PushRegistration) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if reg.DeviceID == "" {
		reg.DeviceID = "default-ios"
	}
	sandboxInt := 0
	if reg.Sandbox {
		sandboxInt = 1
	}
	now := time.Now().UnixMilli()
	_, err := s.db.ExecContext(ctx, `
INSERT INTO push_registrations (
	device_id, voip_push_token, alert_push_token, bundle_id, call_ui_mode, sandbox, updated_at_ms
) VALUES (?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(device_id) DO UPDATE SET
	voip_push_token = CASE WHEN excluded.voip_push_token != '' THEN excluded.voip_push_token ELSE push_registrations.voip_push_token END,
	alert_push_token = CASE WHEN excluded.alert_push_token != '' THEN excluded.alert_push_token ELSE push_registrations.alert_push_token END,
	bundle_id = CASE WHEN excluded.bundle_id != '' THEN excluded.bundle_id ELSE push_registrations.bundle_id END,
	call_ui_mode = CASE WHEN excluded.call_ui_mode != '' THEN excluded.call_ui_mode ELSE push_registrations.call_ui_mode END,
	sandbox = excluded.sandbox,
	updated_at_ms = excluded.updated_at_ms`,
		reg.DeviceID, reg.VoIPPushToken, reg.AlertPushToken, reg.BundleID, reg.CallUIMode, sandboxInt, now,
	)
	return err
}

// ListPushRegistrations loads all registered iOS push targets.
func (s *Store) ListPushRegistrations(ctx context.Context) ([]PushRegistration, error) {
	rows, err := s.db.QueryContext(ctx, `
SELECT device_id, voip_push_token, alert_push_token, bundle_id, call_ui_mode, sandbox, updated_at_ms
FROM push_registrations ORDER BY updated_at_ms DESC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var out []PushRegistration
	for rows.Next() {
		var r PushRegistration
		var sb int
		if err := rows.Scan(&r.DeviceID, &r.VoIPPushToken, &r.AlertPushToken, &r.BundleID, &r.CallUIMode, &sb, &r.UpdatedAtMs); err != nil {
			return nil, err
		}
		r.Sandbox = sb != 0
		out = append(out, r)
	}
	return out, rows.Err()
}
