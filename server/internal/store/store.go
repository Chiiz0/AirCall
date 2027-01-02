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

// PairedDevice represents an enrolled or authenticated Android / iOS endpoint in the device registry.
type PairedDevice struct {
	DeviceID     string `json:"device_id"`
	Role         string `json:"role"`
	AuthMode     string `json:"auth_mode"`
	CredentialFP string `json:"credential_fp"`
	PairedAtMs   int64  `json:"paired_at_ms"`
	LastSeenMs   int64  `json:"last_seen_ms"`
	LastIP       string `json:"last_ip"`
	Revoked      bool   `json:"revoked"`
}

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
		`PRAGMA wal_autocheckpoint = 1000;`,
		`PRAGMA journal_size_limit = 16777216;`,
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
	call_id          TEXT PRIMARY KEY,
	direction        TEXT NOT NULL, -- 'inbound' | 'outbound'
	sub_id           INTEGER NOT NULL,
	slot_index       INTEGER NOT NULL DEFAULT 0,
	sim_label        TEXT NOT NULL DEFAULT '',
	remote_number    TEXT NOT NULL,
	final_state      INTEGER NOT NULL,
	hangup_reason    INTEGER NOT NULL DEFAULT 0,
	started_at_ms    INTEGER NOT NULL,
	answered_at_ms   INTEGER NOT NULL DEFAULT 0,
	ended_at_ms      INTEGER NOT NULL DEFAULT 0,
	intercept_rule   TEXT NOT NULL DEFAULT '',
	intercept_detail TEXT NOT NULL DEFAULT '',
	updated_at_ms    INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_call_logs_started ON call_logs(started_at_ms DESC);

CREATE TABLE IF NOT EXISTS call_shield_policies (
	id             INTEGER PRIMARY KEY CHECK (id = 1),
	proto_blob     BLOB NOT NULL,
	updated_at_ms  INTEGER NOT NULL
);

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

CREATE TABLE IF NOT EXISTS enrollment_tokens (
	code_hash        TEXT PRIMARY KEY,
	label            TEXT NOT NULL DEFAULT '',
	android_redeemed INTEGER NOT NULL DEFAULT 0,
	ios_redeemed     INTEGER NOT NULL DEFAULT 0,
	created_at_ms    INTEGER NOT NULL,
	expires_at_ms    INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS paired_devices (
	device_id      TEXT PRIMARY KEY,
	role           TEXT NOT NULL,
	auth_mode      TEXT NOT NULL DEFAULT '',
	credential_fp  TEXT NOT NULL DEFAULT '',
	paired_at_ms   INTEGER NOT NULL,
	last_seen_ms   INTEGER NOT NULL,
	last_ip        TEXT NOT NULL DEFAULT '',
	revoked        INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS revoked_credentials (
	credential_fp  TEXT PRIMARY KEY,
	device_id      TEXT NOT NULL DEFAULT '',
	revoked_at_ms  INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS spam_intelligence (
	pattern       TEXT NOT NULL,
	is_prefix     INTEGER NOT NULL DEFAULT 0,
	category      TEXT NOT NULL DEFAULT 'SPAM',
	label         TEXT NOT NULL DEFAULT '',
	source        TEXT NOT NULL DEFAULT 'federated_oem',
	feed_url      TEXT NOT NULL DEFAULT '',
	hit_count     INTEGER NOT NULL DEFAULT 1,
	updated_at_ms INTEGER NOT NULL,
	expires_at_ms INTEGER NOT NULL DEFAULT 0,
	PRIMARY KEY (pattern, is_prefix)
);

CREATE INDEX IF NOT EXISTS idx_spam_intel_source ON spam_intelligence(source);
CREATE INDEX IF NOT EXISTS idx_spam_intel_expires ON spam_intelligence(expires_at_ms);

CREATE TABLE IF NOT EXISTS spam_feed_meta (
	id               INTEGER PRIMARY KEY CHECK (id = 1),
	last_sync_at_ms  INTEGER NOT NULL DEFAULT 0,
	last_sync_status TEXT NOT NULL DEFAULT ''
);
`
	if _, err := s.db.Exec(schema); err != nil {
		return fmt.Errorf("migrate schema: %w", err)
	}
	// Idempotent column migrations for existing deployments upgrading in place.
	_, _ = s.db.Exec(`ALTER TABLE call_logs ADD COLUMN intercept_rule TEXT NOT NULL DEFAULT '';`)
	_, _ = s.db.Exec(`ALTER TABLE call_logs ADD COLUMN intercept_detail TEXT NOT NULL DEFAULT '';`)
	return nil
}

// Close checkpoints the WAL file cleanly and closes the SQLite handle.
func (s *Store) Close() error {
	s.mu.Lock()
	_, _ = s.db.Exec(`PRAGMA wal_checkpoint(TRUNCATE);`)
	s.mu.Unlock()
	return s.db.Close()
}

// NormalizePhoneNumber canonicalizes mainland China (+86/0086) and international numbers
// so carrier SMSC and ContentObserver records deduplicate reliably.
func NormalizePhoneNumber(raw string) string {
	var b strings.Builder
	for i, r := range strings.TrimSpace(raw) {
		if r >= '0' && r <= '9' {
			b.WriteRune(r)
		} else if r == '+' && i == 0 {
			b.WriteRune(r)
		}
	}
	s := b.String()
	if strings.HasPrefix(s, "+86") && len(s) > 6 {
		return s[3:]
	}
	if strings.HasPrefix(s, "0086") && len(s) > 7 {
		return s[4:]
	}
	return s
}

func computeSMSDedupKey(direction, peerNumber, body string, tsMs int64) string {
	normPeer := NormalizePhoneNumber(peerNumber)
	windowBucket := tsMs / 5000 // Primary 5-second bucket; adjacent window checked in SaveInboundSMS
	sum := sha256.Sum256([]byte(fmt.Sprintf("%s|%s|%s|%d", direction, normPeer, body, windowBucket)))
	return hex.EncodeToString(sum[:])
}

// SaveInboundSMS persists an inbound SMS idempotently.
// Returns inserted=false if msg_id or any matching [normalized_sender, sha256(body), <=5s_window] record already exists.
func (s *Store) SaveInboundSMS(ctx context.Context, msg *bridgev1.SmsInbound) (inserted bool, canonical *bridgev1.SmsInbound, err error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	now := time.Now().UnixMilli()
	ts := msg.TimestampMs
	if ts == 0 {
		ts = now
	}
	normSender := NormalizePhoneNumber(msg.Sender)

	// Sliding +/-5000ms deduplication check across normalized sender & exact body (eliminates bucket-boundary straddle).
	dupRows, err := s.db.QueryContext(ctx, `
SELECT msg_id, sub_id, slot_index, sim_label, peer_number, body, is_flash, timestamp_ms
FROM sms_messages
WHERE direction = 'inbound' AND (msg_id = ? OR (body = ? AND timestamp_ms BETWEEN ? AND ?))
ORDER BY timestamp_ms DESC`,
		msg.MsgId, msg.Body, ts-5000, ts+5000,
	)
	if err != nil {
		return false, nil, fmt.Errorf("query inbound sms duplicates: %w", err)
	}
	var matched *bridgev1.SmsInbound
	for dupRows.Next() {
		cand := &bridgev1.SmsInbound{}
		var flashInt int
		if err := dupRows.Scan(
			&cand.MsgId, &cand.SubId, &cand.SlotIndex, &cand.SimLabel,
			&cand.Sender, &cand.Body, &flashInt, &cand.TimestampMs,
		); err != nil {
			_ = dupRows.Close()
			return false, nil, fmt.Errorf("scan inbound sms duplicate: %w", err)
		}
		if cand.MsgId == msg.MsgId || NormalizePhoneNumber(cand.Sender) == normSender {
			cand.IsFlashSms = flashInt != 0
			matched = cand
			break
		}
	}
	if err := dupRows.Close(); err != nil {
		return false, nil, fmt.Errorf("close inbound sms duplicates: %w", err)
	}
	if err := dupRows.Err(); err != nil {
		return false, nil, fmt.Errorf("read inbound sms duplicates: %w", err)
	}
	if matched != nil {
		return false, matched, nil
	}

	dedupKey := computeSMSDedupKey("inbound", normSender, msg.Body, ts)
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
	rows, err := res.RowsAffected()
	if err != nil {
		return false, nil, fmt.Errorf("check inbound sms insert: %w", err)
	}
	if rows > 0 {
		s.pruneBoundedLocked(ctx)
		cloned := proto.Clone(msg).(*bridgev1.SmsInbound)
		cloned.TimestampMs = ts
		return true, cloned, nil
	}

	// Fetch existing canonical record matching either msg_id or dedup_key.
	row := s.db.QueryRowContext(ctx, `
SELECT msg_id, sub_id, slot_index, sim_label, peer_number, body, is_flash, timestamp_ms
FROM sms_messages WHERE direction = 'inbound' AND (msg_id = ? OR dedup_key = ?) LIMIT 1`, msg.MsgId, dedupKey)
	existing := &bridgev1.SmsInbound{}
	var flashInt int
	if err := row.Scan(
		&existing.MsgId, &existing.SubId, &existing.SlotIndex, &existing.SimLabel,
		&existing.Sender, &existing.Body, &flashInt, &existing.TimestampMs,
	); err != nil {
		return false, nil, fmt.Errorf("verify existing inbound sms: %w", err)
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

// OutboundEnqueueState reports whether an outbound SMS msg_id was already recorded/dispatched,
// plus any terminal/progress delivery status already reported by Android so reconnecting iPhones catch up without re-sending!
type OutboundEnqueueState struct {
	AlreadySentToAndroid bool
	CurrentStatus        bridgev1.SmsDeliveryStatus
	ErrorCode            int32
	ErrorDetail          string
	UpdatedAtMs          int64
}

// EnqueueOutboundSMS stores an outbound SMS initiated by iOS idempotently.
// If msg_id was already sent to Android (e.g. iOS re-flushed its queue after a transient Wi-Fi drop),
// AlreadySentToAndroid is returned as true so Hub NEVER double-submits the SMS to the carrier!
func (s *Store) EnqueueOutboundSMS(ctx context.Context, msg *bridgev1.SmsOutbound) (OutboundEnqueueState, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	var existingSent, existingStatus, existingErrCode int32
	var existingErrDetail string
	var existingUpdated int64
	err := s.db.QueryRowContext(ctx, `
SELECT sent_to_android, status, error_code, error_detail, updated_at_ms
FROM sms_messages WHERE msg_id = ? AND direction = 'outbound' LIMIT 1`, msg.MsgId).Scan(
		&existingSent, &existingStatus, &existingErrCode, &existingErrDetail, &existingUpdated,
	)
	if err == nil {
		return OutboundEnqueueState{
			AlreadySentToAndroid: existingSent != 0,
			CurrentStatus:        bridgev1.SmsDeliveryStatus(existingStatus),
			ErrorCode:            existingErrCode,
			ErrorDetail:          existingErrDetail,
			UpdatedAtMs:          existingUpdated,
		}, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return OutboundEnqueueState{}, err
	}

	now := time.Now().UnixMilli()
	dedupKey := computeSMSDedupKey("outbound:"+msg.MsgId, msg.Recipient, msg.Body, now)
	_, err = s.db.ExecContext(ctx, `
INSERT OR IGNORE INTO sms_messages (
	msg_id, dedup_key, direction, sub_id, slot_index, sim_label,
	peer_number, body, is_flash, status, acked_by_ios, sent_to_android,
	timestamp_ms, updated_at_ms
) VALUES (?, ?, 'outbound', ?, 0, '', ?, ?, 0, ?, 1, 0, ?, ?)`,
		msg.MsgId, dedupKey, msg.SubId, msg.Recipient, msg.Body,
		int32(bridgev1.SmsDeliveryStatus_SMS_DELIVERY_STATUS_QUEUED),
		now, now,
	)
	return OutboundEnqueueState{
		AlreadySentToAndroid: false,
		CurrentStatus:        bridgev1.SmsDeliveryStatus_SMS_DELIVERY_STATUS_QUEUED,
		UpdatedAtMs:          now,
	}, err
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
	final_state, hangup_reason, started_at_ms, answered_at_ms, ended_at_ms,
	intercept_rule, intercept_detail, updated_at_ms
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(call_id) DO UPDATE SET
	slot_index = CASE WHEN excluded.sim_label != '' OR excluded.slot_index != 0 THEN excluded.slot_index ELSE call_logs.slot_index END,
	sim_label = CASE WHEN excluded.sim_label != '' THEN excluded.sim_label ELSE call_logs.sim_label END,
	final_state = excluded.final_state,
	hangup_reason = CASE WHEN excluded.hangup_reason != 0 THEN excluded.hangup_reason ELSE call_logs.hangup_reason END,
	answered_at_ms = CASE WHEN excluded.answered_at_ms != 0 THEN excluded.answered_at_ms ELSE call_logs.answered_at_ms END,
	ended_at_ms = CASE WHEN excluded.ended_at_ms != 0 THEN excluded.ended_at_ms ELSE call_logs.ended_at_ms END,
	intercept_rule = CASE WHEN excluded.intercept_rule != '' THEN excluded.intercept_rule ELSE call_logs.intercept_rule END,
	intercept_detail = CASE WHEN excluded.intercept_detail != '' THEN excluded.intercept_detail ELSE call_logs.intercept_detail END,
	updated_at_ms = excluded.updated_at_ms`,
		entry.CallId, entry.Direction, entry.SubId, entry.SlotIndex, entry.SimLabel, entry.RemoteNumber,
		int32(entry.FinalState), int32(entry.HangupReason), entry.StartedAtMs, entry.AnsweredAtMs, entry.EndedAtMs,
		entry.InterceptRule, entry.InterceptDetail, now,
	)
	if err == nil && entry.FinalState == bridgev1.CallState_CALL_STATE_ENDED {
		s.pruneBoundedLocked(ctx)
	}
	return err
}

// SaveInterceptedCall persists an intercepted incoming call idempotently across a +/-8s sliding window
// so dual screening layers (CallScreeningService + CallLog observer / server fallback) never create duplicate rows.
func (s *Store) SaveInterceptedCall(ctx context.Context, entry *bridgev1.CallLogEntry) (bool, *bridgev1.CallLogEntry, error) {
	if entry == nil {
		return false, nil, errors.New("nil call log entry")
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	now := time.Now().UnixMilli()
	ts := entry.StartedAtMs
	if ts <= 0 {
		ts = now
	}
	ended := entry.EndedAtMs
	if ended <= 0 {
		ended = ts
	}
	callID := strings.TrimSpace(entry.CallId)
	if callID == "" {
		callID = fmt.Sprintf("intercept-%d", ts)
	}
	normCaller := NormalizePhoneNumber(entry.RemoteNumber)

	rows, err := s.db.QueryContext(ctx, `
SELECT call_id, direction, sub_id, slot_index, sim_label, remote_number,
       final_state, hangup_reason, started_at_ms, answered_at_ms, ended_at_ms,
       intercept_rule, intercept_detail
FROM call_logs
WHERE call_id = ?
   OR (hangup_reason = ? AND slot_index = ? AND started_at_ms BETWEEN ? AND ?)
ORDER BY started_at_ms DESC`,
		callID, int32(bridgev1.HangupReason_HANGUP_REASON_SPAM_INTERCEPTED),
		entry.SlotIndex, ts-8000, ts+8000,
	)
	if err == nil {
		var existing *bridgev1.CallLogEntry
		for rows.Next() {
			cand := &bridgev1.CallLogEntry{}
			var stInt, rsInt int32
			if scanErr := rows.Scan(
				&cand.CallId, &cand.Direction, &cand.SubId, &cand.SlotIndex, &cand.SimLabel,
				&cand.RemoteNumber, &stInt, &rsInt, &cand.StartedAtMs, &cand.AnsweredAtMs, &cand.EndedAtMs,
				&cand.InterceptRule, &cand.InterceptDetail,
			); scanErr == nil {
				cand.FinalState = bridgev1.CallState(stInt)
				cand.HangupReason = bridgev1.HangupReason(rsInt)
				if cand.CallId == callID || NormalizePhoneNumber(cand.RemoteNumber) == normCaller {
					existing = cand
					break
				}
			}
		}
		_ = rows.Close()
		if existing != nil {
			return false, existing, nil
		}
	}

	canonical := proto.Clone(entry).(*bridgev1.CallLogEntry)
	canonical.CallId = callID
	if canonical.Direction == "" {
		canonical.Direction = "inbound"
	}
	canonical.FinalState = bridgev1.CallState_CALL_STATE_ENDED
	canonical.HangupReason = bridgev1.HangupReason_HANGUP_REASON_SPAM_INTERCEPTED
	canonical.StartedAtMs = ts
	canonical.EndedAtMs = ended

	_, err = s.db.ExecContext(ctx, `
INSERT INTO call_logs (
	call_id, direction, sub_id, slot_index, sim_label, remote_number,
	final_state, hangup_reason, started_at_ms, answered_at_ms, ended_at_ms,
	intercept_rule, intercept_detail, updated_at_ms
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, ?, ?)`,
		canonical.CallId, canonical.Direction, canonical.SubId, canonical.SlotIndex, canonical.SimLabel,
		canonical.RemoteNumber, int32(canonical.FinalState), int32(canonical.HangupReason),
		canonical.StartedAtMs, canonical.EndedAtMs, canonical.InterceptRule, canonical.InterceptDetail, now,
	)
	if err != nil {
		return false, nil, err
	}
	s.pruneBoundedLocked(ctx)
	return true, canonical, nil
}

func (s *Store) pruneBoundedLocked(ctx context.Context) {
	// Retain latest 5,000 acknowledged SMS messages and 1,000 call history entries for unattended longevity.
	_, _ = s.db.ExecContext(ctx, `
DELETE FROM sms_messages
WHERE acked_by_ios = 1 AND sent_to_android = 1
  AND msg_id NOT IN (
    SELECT msg_id FROM sms_messages ORDER BY timestamp_ms DESC LIMIT 5000
  )`)
	_, _ = s.db.ExecContext(ctx, `
DELETE FROM call_logs
WHERE call_id NOT IN (
  SELECT call_id FROM call_logs ORDER BY started_at_ms DESC LIMIT 1000
)`)
}

// ListRecentCalls returns call logs newer than sinceMs (or latest N if sinceMs == 0).
func (s *Store) ListRecentCalls(ctx context.Context, sinceMs int64, limit int) ([]*bridgev1.CallLogEntry, error) {
	if limit <= 0 {
		limit = 150
	}
	rows, err := s.db.QueryContext(ctx, `
SELECT call_id, direction, sub_id, slot_index, sim_label, remote_number,
       final_state, hangup_reason, started_at_ms, answered_at_ms, ended_at_ms,
       intercept_rule, intercept_detail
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
			&item.InterceptRule, &item.InterceptDetail,
		); err != nil {
			return nil, err
		}
		item.FinalState = bridgev1.CallState(stateInt)
		item.HangupReason = bridgev1.HangupReason(reasonInt)
		out = append(out, item)
	}
	return out, rows.Err()
}

// SaveCallShieldPolicy persists the authoritative dual-SIM CallShieldPolicy configured from iOS/Android.
func (s *Store) SaveCallShieldPolicy(ctx context.Context, policy *bridgev1.CallShieldPolicy) error {
	if policy == nil {
		return nil
	}
	now := time.Now().UnixMilli()
	if policy.UpdatedAtMs <= 0 {
		policy.UpdatedAtMs = now
	}
	blob, err := proto.Marshal(policy)
	if err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	_, err = s.db.ExecContext(ctx, `
INSERT INTO call_shield_policies (id, proto_blob, updated_at_ms)
VALUES (1, ?, ?)
ON CONFLICT(id) DO UPDATE SET proto_blob = excluded.proto_blob, updated_at_ms = excluded.updated_at_ms`,
		blob, policy.UpdatedAtMs,
	)
	return err
}

// LoadCallShieldPolicy loads the persisted CallShieldPolicy or returns nil if none has been saved yet.
func (s *Store) LoadCallShieldPolicy(ctx context.Context) (*bridgev1.CallShieldPolicy, error) {
	var blob []byte
	err := s.db.QueryRowContext(ctx, `SELECT proto_blob FROM call_shield_policies WHERE id = 1`).Scan(&blob)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	pol := &bridgev1.CallShieldPolicy{}
	if err := proto.Unmarshal(blob, pol); err != nil {
		return nil, err
	}
	return pol, nil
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

// ClearInvalidPushToken scrubs a dead VoIP or Alert APNs token reported as 410 Unregistered / BadDeviceToken by Apple.
func (s *Store) ClearInvalidPushToken(ctx context.Context, deadToken string) error {
	deadToken = strings.TrimSpace(deadToken)
	if deadToken == "" {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	_, err := s.db.ExecContext(ctx, `
UPDATE push_registrations
SET voip_push_token = CASE WHEN voip_push_token = ? THEN '' ELSE voip_push_token END,
    alert_push_token = CASE WHEN alert_push_token = ? THEN '' ELSE alert_push_token END,
    updated_at_ms = ?
WHERE voip_push_token = ? OR alert_push_token = ?`,
		deadToken, deadToken, time.Now().UnixMilli(), deadToken, deadToken,
	)
	return err
}

func normalizeEnrollmentCode(raw string) string {
	var b strings.Builder
	for _, r := range strings.ToUpper(strings.TrimSpace(raw)) {
		if (r >= '0' && r <= '9') || (r >= 'A' && r <= 'Z') {
			b.WriteRune(r)
		}
	}
	return b.String()
}

func hashEnrollmentCode(raw string) string {
	norm := normalizeEnrollmentCode(raw)
	if norm == "" {
		return ""
	}
	sum := sha256.Sum256([]byte("cellbridge-enroll-v1:" + norm))
	return hex.EncodeToString(sum[:])
}

// CreateEnrollmentToken stores a SHA-256 hashed short-lived enrollment code valid for 1 Android + 1 iOS redemption.
func (s *Store) CreateEnrollmentToken(ctx context.Context, rawCode, label string, ttl time.Duration) error {
	h := hashEnrollmentCode(rawCode)
	if h == "" {
		return errors.New("empty enrollment code")
	}
	if ttl <= 0 {
		ttl = 15 * time.Minute
	}
	nowMs := time.Now().UnixMilli()
	expMs := time.Now().Add(ttl).UnixMilli()

	s.mu.Lock()
	defer s.mu.Unlock()
	_, _ = s.db.ExecContext(ctx, `DELETE FROM enrollment_tokens WHERE expires_at_ms < ?`, nowMs-24*3600*1000)
	_, err := s.db.ExecContext(ctx, `
INSERT OR REPLACE INTO enrollment_tokens (code_hash, label, android_redeemed, ios_redeemed, created_at_ms, expires_at_ms)
VALUES (?, ?, 0, 0, ?, ?)`,
		h, label, nowMs, expMs,
	)
	return err
}

// RedeemEnrollmentToken atomically consumes the role slot ("android" or "ios") for rawCode if valid and unexpired.
func (s *Store) RedeemEnrollmentToken(ctx context.Context, rawCode, role string) (bool, error) {
	h := hashEnrollmentCode(rawCode)
	if h == "" {
		return false, nil
	}
	nowMs := time.Now().UnixMilli()

	var query string
	switch strings.ToLower(strings.TrimSpace(role)) {
	case "android":
		query = `UPDATE enrollment_tokens SET android_redeemed = 1 WHERE code_hash = ? AND expires_at_ms > ? AND android_redeemed = 0`
	case "ios":
		query = `UPDATE enrollment_tokens SET ios_redeemed = 1 WHERE code_hash = ? AND expires_at_ms > ? AND ios_redeemed = 0`
	default:
		return false, errors.New("invalid enrollment role")
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	res, err := s.db.ExecContext(ctx, query, h, nowMs)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n == 1, nil
}

// CountEnrollmentTokens returns the total number of enrollment tokens ever created (used to detect first-boot bootstrap).
func (s *Store) CountEnrollmentTokens(ctx context.Context) (int, error) {
	var count int
	err := s.db.QueryRowContext(ctx, `SELECT COUNT(*) FROM enrollment_tokens`).Scan(&count)
	return count, err
}

// RegisterEnrolledDevice records a freshly enrolled Android or iOS device, clearing any prior device_id revocation
// while keeping any previously revoked credential fingerprints permanently blocked in revoked_credentials.
func (s *Store) RegisterEnrolledDevice(ctx context.Context, deviceID, role, authMode, credentialFP, remoteIP string) error {
	deviceID = strings.TrimSpace(deviceID)
	if deviceID == "" {
		return errors.New("device_id required")
	}
	now := time.Now().UnixMilli()
	s.mu.Lock()
	defer s.mu.Unlock()
	_, err := s.db.ExecContext(ctx, `
INSERT INTO paired_devices (device_id, role, auth_mode, credential_fp, paired_at_ms, last_seen_ms, last_ip, revoked)
VALUES (?, ?, ?, ?, ?, ?, ?, 0)
ON CONFLICT(device_id) DO UPDATE SET
	role = excluded.role,
	auth_mode = excluded.auth_mode,
	credential_fp = excluded.credential_fp,
	last_seen_ms = excluded.last_seen_ms,
	last_ip = excluded.last_ip,
	revoked = 0`,
		deviceID, role, authMode, credentialFP, now, now, remoteIP,
	)
	return err
}

// TouchPairedDevice updates liveness metadata when an authenticated peer connects on /ws.
func (s *Store) TouchPairedDevice(ctx context.Context, deviceID, role, authMode, credentialFP, remoteIP string) error {
	deviceID = strings.TrimSpace(deviceID)
	if deviceID == "" {
		return nil
	}
	now := time.Now().UnixMilli()
	s.mu.Lock()
	defer s.mu.Unlock()
	_, err := s.db.ExecContext(ctx, `
INSERT INTO paired_devices (device_id, role, auth_mode, credential_fp, paired_at_ms, last_seen_ms, last_ip, revoked)
VALUES (?, ?, ?, ?, ?, ?, ?, 0)
ON CONFLICT(device_id) DO UPDATE SET
	role = excluded.role,
	auth_mode = excluded.auth_mode,
	credential_fp = CASE WHEN excluded.credential_fp != '' THEN excluded.credential_fp ELSE paired_devices.credential_fp END,
	last_seen_ms = excluded.last_seen_ms,
	last_ip = CASE WHEN excluded.last_ip != '' THEN excluded.last_ip ELSE paired_devices.last_ip END`,
		deviceID, role, authMode, credentialFP, now, now, remoteIP,
	)
	return err
}

// IsDeviceOrCredentialRevoked checks whether either the cryptographic credential fingerprint (mTLS cert / JWT)
// or the device_id / verified JWT/mTLS subject has been revoked by the operator.
func (s *Store) IsDeviceOrCredentialRevoked(ctx context.Context, deviceID, verifiedSubject, credentialFP string) (bool, error) {
	if credentialFP != "" {
		var hit int
		err := s.db.QueryRowContext(ctx, `SELECT 1 FROM revoked_credentials WHERE credential_fp = ? LIMIT 1`, credentialFP).Scan(&hit)
		if err == nil && hit == 1 {
			return true, nil
		}
		if err != nil && !errors.Is(err, sql.ErrNoRows) {
			return false, err
		}
	}

	var hit int
	err := s.db.QueryRowContext(ctx, `
SELECT 1 FROM paired_devices
WHERE revoked = 1 AND (device_id = ? OR (? != '' AND device_id = ?))
LIMIT 1`, deviceID, verifiedSubject, verifiedSubject).Scan(&hit)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	return hit == 1, nil
}

// RevokeDevice marks deviceID as revoked, blacklists its credential fingerprint, and clears its APNs/VoIP push tokens.
func (s *Store) RevokeDevice(ctx context.Context, deviceID string) (bool, error) {
	deviceID = strings.TrimSpace(deviceID)
	if deviceID == "" {
		return false, errors.New("device_id required")
	}
	now := time.Now().UnixMilli()
	s.mu.Lock()
	defer s.mu.Unlock()

	var credFP string
	_ = s.db.QueryRowContext(ctx, `SELECT credential_fp FROM paired_devices WHERE device_id = ?`, deviceID).Scan(&credFP)

	res, err := s.db.ExecContext(ctx, `UPDATE paired_devices SET revoked = 1, last_seen_ms = ? WHERE device_id = ?`, now, deviceID)
	if err != nil {
		return false, err
	}
	affected, _ := res.RowsAffected()
	if credFP != "" {
		if _, err := s.db.ExecContext(ctx, `
INSERT OR REPLACE INTO revoked_credentials (credential_fp, device_id, revoked_at_ms)
VALUES (?, ?, ?)`, credFP, deviceID, now); err != nil {
			return false, fmt.Errorf("blacklist credential: %w", err)
		}
	}
	if _, err := s.db.ExecContext(ctx, `DELETE FROM push_registrations WHERE device_id = ?`, deviceID); err != nil {
		return false, fmt.Errorf("clear push tokens: %w", err)
	}
	return affected > 0, nil
}

// RevocationCounts returns how many credentials and devices are currently revoked, so a running server can
// cheaply notice revocations written by the separate `devices revoke` process.
func (s *Store) RevocationCounts(ctx context.Context) (credentials, devices int, err error) {
	err = s.db.QueryRowContext(ctx, `
SELECT (SELECT COUNT(*) FROM revoked_credentials),
       (SELECT COUNT(*) FROM paired_devices WHERE revoked = 1)`).Scan(&credentials, &devices)
	return credentials, devices, err
}

const deleteRevokedPushRegistrations = `
DELETE FROM push_registrations WHERE device_id IN (SELECT device_id FROM paired_devices WHERE revoked = 1)`

// PurgeRevokedPushRegistrations removes push tokens a revoked device re-registered before its session was closed.
func (s *Store) PurgeRevokedPushRegistrations(ctx context.Context) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, err := s.db.ExecContext(ctx, deleteRevokedPushRegistrations)
	return err
}

// UnrevokeDevice restores access for a previously revoked device_id and its latest credential_fp.
func (s *Store) UnrevokeDevice(ctx context.Context, deviceID string) (bool, error) {
	deviceID = strings.TrimSpace(deviceID)
	if deviceID == "" {
		return false, errors.New("device_id required")
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	var credFP string
	_ = s.db.QueryRowContext(ctx, `SELECT credential_fp FROM paired_devices WHERE device_id = ?`, deviceID).Scan(&credFP)

	res, err := s.db.ExecContext(ctx, `UPDATE paired_devices SET revoked = 0 WHERE device_id = ?`, deviceID)
	if err != nil {
		return false, err
	}
	if credFP != "" {
		_, _ = s.db.ExecContext(ctx, `DELETE FROM revoked_credentials WHERE credential_fp = ?`, credFP)
	}
	affected, _ := res.RowsAffected()
	return affected > 0, nil
}

// ListPairedDevices returns all registered Android and iOS devices ordered by most recent activity.
func (s *Store) ListPairedDevices(ctx context.Context) ([]PairedDevice, error) {
	rows, err := s.db.QueryContext(ctx, `
SELECT device_id, role, auth_mode, credential_fp, paired_at_ms, last_seen_ms, last_ip, revoked
FROM paired_devices
ORDER BY last_seen_ms DESC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var out []PairedDevice
	for rows.Next() {
		var d PairedDevice
		var revInt int
		if err := rows.Scan(&d.DeviceID, &d.Role, &d.AuthMode, &d.CredentialFP, &d.PairedAtMs, &d.LastSeenMs, &d.LastIP, &revInt); err != nil {
			return nil, err
		}
		d.Revoked = revInt != 0
		out = append(out, d)
	}
	return out, rows.Err()
}

// SpamIntelRecord represents an exact number or prefix rule in CellBridge's self-hosted Cloud Spam Intelligence DB.
type SpamIntelRecord struct {
	Pattern     string
	IsPrefix    bool
	Category    string
	Label       string
	Source      string // "federated_oem" | "remote_feed" | "webhook_cache"
	FeedURL     string
	HitCount    int32
	UpdatedAtMs int64
	ExpiresAtMs int64
}

// SpamIntelStats summarizes the active Cloud Spam Intelligence database for iOS UI display.
type SpamIntelStats struct {
	TotalCount         int32
	FederatedCount     int32
	LastFeedSyncAtMs   int64
	LastFeedSyncStatus string
}

func sanitizeIntelPattern(raw string, isPrefix bool) (string, bool) {
	trimmed := strings.TrimSpace(raw)
	if strings.HasSuffix(trimmed, "*") {
		isPrefix = true
		trimmed = strings.TrimSuffix(trimmed, "*")
	}
	var cleaned strings.Builder
	digitCount := 0
	for i, r := range strings.TrimSpace(trimmed) {
		if r >= '0' && r <= '9' {
			cleaned.WriteRune(r)
			digitCount++
		} else if r == '+' && i == 0 {
			cleaned.WriteRune(r)
		}
	}
	s := cleaned.String()
	if isPrefix {
		if digitCount < 3 {
			return "", true
		}
		if strings.HasPrefix(s, "+86") && len(s) > 5 {
			s = s[3:]
		} else if strings.HasPrefix(s, "0086") && len(s) > 6 {
			s = s[4:]
		}
		return s, true
	}
	if digitCount < 5 {
		return "", false
	}
	return NormalizePhoneNumber(s), false
}

// UpsertFederatedSpamIntel stores or increments spam intelligence entries learned from OEM cloud interceptions or webhooks.
func (s *Store) UpsertFederatedSpamIntel(ctx context.Context, records []SpamIntelRecord, defaultTTLMs int64) (int, error) {
	if len(records) == 0 {
		return 0, nil
	}
	now := time.Now().UnixMilli()
	if defaultTTLMs <= 0 {
		defaultTTLMs = 90 * 24 * 3600 * 1000 // 90 days default decay so recycled carrier numbers age out safely
	}

	s.mu.Lock()
	defer s.mu.Unlock()

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return 0, err
	}
	defer func() { _ = tx.Rollback() }()

	stmt, err := tx.PrepareContext(ctx, `
INSERT INTO spam_intelligence (
	pattern, is_prefix, category, label, source, feed_url, hit_count, updated_at_ms, expires_at_ms
) VALUES (?, ?, ?, ?, ?, ?, 1, ?, ?)
ON CONFLICT(pattern, is_prefix) DO UPDATE SET
	hit_count = spam_intelligence.hit_count + 1,
	category = CASE WHEN excluded.category != '' THEN excluded.category ELSE spam_intelligence.category END,
	label = CASE WHEN excluded.label != '' THEN excluded.label ELSE spam_intelligence.label END,
	updated_at_ms = excluded.updated_at_ms,
	expires_at_ms = CASE WHEN excluded.expires_at_ms > spam_intelligence.expires_at_ms THEN excluded.expires_at_ms ELSE spam_intelligence.expires_at_ms END`)
	if err != nil {
		return 0, err
	}
	defer stmt.Close()

	upserted := 0
	for _, r := range records {
		pat, isPref := sanitizeIntelPattern(r.Pattern, r.IsPrefix)
		if pat == "" {
			continue
		}
		prefInt := 0
		if isPref {
			prefInt = 1
		}
		cat := strings.TrimSpace(r.Category)
		if cat == "" {
			cat = "OEM_CLOUD_MARK"
		}
		src := strings.TrimSpace(r.Source)
		if src == "" {
			src = "federated_oem"
		}
		exp := r.ExpiresAtMs
		if exp <= 0 {
			exp = now + defaultTTLMs
		}
		if _, err := stmt.ExecContext(ctx, pat, prefInt, cat, strings.TrimSpace(r.Label), src, strings.TrimSpace(r.FeedURL), now, exp); err == nil {
			upserted++
		}
	}
	if err := tx.Commit(); err != nil {
		return 0, err
	}
	return upserted, nil
}

// ReplaceRemoteFeedSpamIntel atomically refreshes all remote-feed rules in spam_intelligence and records sync metadata.
func (s *Store) ReplaceRemoteFeedSpamIntel(ctx context.Context, records []SpamIntelRecord, syncAtMs int64, status string) error {
	if syncAtMs <= 0 {
		syncAtMs = time.Now().UnixMilli()
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()

	if _, err := tx.ExecContext(ctx, `DELETE FROM spam_intelligence WHERE source = 'remote_feed'`); err != nil {
		return err
	}
	// Alsoopportunistically prune expired federated/webhook entries.
	_, _ = tx.ExecContext(ctx, `DELETE FROM spam_intelligence WHERE expires_at_ms > 0 AND expires_at_ms <= ?`, syncAtMs)

	if len(records) > 0 {
		stmt, err := tx.PrepareContext(ctx, `
INSERT INTO spam_intelligence (
	pattern, is_prefix, category, label, source, feed_url, hit_count, updated_at_ms, expires_at_ms
) VALUES (?, ?, ?, ?, 'remote_feed', ?, 1, ?, 0)
ON CONFLICT(pattern, is_prefix) DO NOTHING`)
		if err != nil {
			return err
		}
		defer stmt.Close()

		for _, r := range records {
			pat, isPref := sanitizeIntelPattern(r.Pattern, r.IsPrefix)
			if pat == "" {
				continue
			}
			prefInt := 0
			if isPref {
				prefInt = 1
			}
			cat := strings.TrimSpace(r.Category)
			if cat == "" {
				cat = "REMOTE_FEED"
			}
			_, _ = stmt.ExecContext(ctx, pat, prefInt, cat, strings.TrimSpace(r.Label), strings.TrimSpace(r.FeedURL), syncAtMs)
		}
	}

	if _, err := tx.ExecContext(ctx, `
INSERT INTO spam_feed_meta (id, last_sync_at_ms, last_sync_status)
VALUES (1, ?, ?)
ON CONFLICT(id) DO UPDATE SET
	last_sync_at_ms = excluded.last_sync_at_ms,
	last_sync_status = excluded.last_sync_status`, syncAtMs, status); err != nil {
		return err
	}
	return tx.Commit()
}

// LookupSpamIntel performs an O(1) indexed lookup across exact numbers and candidate prefixes (lengths 3..12).
func (s *Store) LookupSpamIntel(ctx context.Context, rawCaller string, nowMs int64) (*SpamIntelRecord, error) {
	if nowMs <= 0 {
		nowMs = time.Now().UnixMilli()
	}
	norm := NormalizePhoneNumber(rawCaller)
	if norm == "" {
		return nil, nil
	}

	exactCandidates := []string{norm}
	var digitsOnly strings.Builder
	for _, r := range norm {
		if r >= '0' && r <= '9' {
			digitsOnly.WriteRune(r)
		}
	}
	dStr := digitsOnly.String()
	if len(dStr) >= 11 {
		tail11 := dStr[len(dStr)-11:]
		if tail11 != norm {
			exactCandidates = append(exactCandidates, tail11)
		}
	}

	// 1. Exact number match via PRIMARY KEY (pattern, is_prefix=0)
	for _, cand := range exactCandidates {
		var rec SpamIntelRecord
		var prefInt int
		err := s.db.QueryRowContext(ctx, `
SELECT pattern, is_prefix, category, label, source, feed_url, hit_count, updated_at_ms, expires_at_ms
FROM spam_intelligence
WHERE is_prefix = 0 AND pattern = ? AND (expires_at_ms = 0 OR expires_at_ms > ?)
LIMIT 1`, cand, nowMs).Scan(
			&rec.Pattern, &prefInt, &rec.Category, &rec.Label, &rec.Source,
			&rec.FeedURL, &rec.HitCount, &rec.UpdatedAtMs, &rec.ExpiresAtMs,
		)
		if err == nil {
			rec.IsPrefix = prefInt != 0
			return &rec, nil
		}
	}

	// 2. Indexed prefix match across candidate prefixes of length 3..12 (longest/most-specific wins)
	var rawClean strings.Builder
	for i, r := range strings.TrimSpace(rawCaller) {
		if r >= '0' && r <= '9' {
			rawClean.WriteRune(r)
		} else if r == '+' && i == 0 {
			rawClean.WriteRune(r)
		}
	}
	prefSet := make(map[string]struct{}, 20)
	var prefArgs []any
	addPrefixes := func(str string) {
		maxLen := len(str)
		if maxLen > 12 {
			maxLen = 12
		}
		for l := 3; l <= maxLen; l++ {
			sub := str[:l]
			if _, dup := prefSet[sub]; !dup {
				prefSet[sub] = struct{}{}
				prefArgs = append(prefArgs, sub)
			}
		}
	}
	addPrefixes(norm)
	if rc := rawClean.String(); rc != norm {
		addPrefixes(rc)
	}
	if len(prefArgs) == 0 {
		return nil, nil
	}

	placeholders := strings.Repeat("?,", len(prefArgs))
	placeholders = placeholders[:len(placeholders)-1]
	prefArgs = append(prefArgs, nowMs)

	query := fmt.Sprintf(`
SELECT pattern, is_prefix, category, label, source, feed_url, hit_count, updated_at_ms, expires_at_ms
FROM spam_intelligence
WHERE is_prefix = 1 AND pattern IN (%s) AND (expires_at_ms = 0 OR expires_at_ms > ?)
ORDER BY length(pattern) DESC
LIMIT 1`, placeholders)

	var rec SpamIntelRecord
	var prefInt int
	err := s.db.QueryRowContext(ctx, query, prefArgs...).Scan(
		&rec.Pattern, &prefInt, &rec.Category, &rec.Label, &rec.Source,
		&rec.FeedURL, &rec.HitCount, &rec.UpdatedAtMs, &rec.ExpiresAtMs,
	)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	rec.IsPrefix = prefInt != 0
	return &rec, nil
}

// DeleteSpamIntelForWhitelist removes any federated or cached spam mark for numbers explicitly whitelisted by the user.
func (s *Store) DeleteSpamIntelForWhitelist(ctx context.Context, whitelist []string) error {
	if len(whitelist) == 0 {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, raw := range whitelist {
		norm := NormalizePhoneNumber(raw)
		if norm != "" {
			_, _ = s.db.ExecContext(ctx, `DELETE FROM spam_intelligence WHERE is_prefix = 0 AND pattern = ?`, norm)
		}
	}
	return nil
}

// GetSpamIntelStats returns active row counts and latest remote feed sync status.
func (s *Store) GetSpamIntelStats(ctx context.Context, nowMs int64) (SpamIntelStats, error) {
	if nowMs <= 0 {
		nowMs = time.Now().UnixMilli()
	}
	var st SpamIntelStats
	_ = s.db.QueryRowContext(ctx, `
SELECT
	COUNT(*),
	COALESCE(SUM(CASE WHEN source = 'federated_oem' THEN 1 ELSE 0 END), 0)
FROM spam_intelligence
WHERE expires_at_ms = 0 OR expires_at_ms > ?`, nowMs).Scan(&st.TotalCount, &st.FederatedCount)

	_ = s.db.QueryRowContext(ctx, `
SELECT last_sync_at_ms, last_sync_status FROM spam_feed_meta WHERE id = 1`).Scan(&st.LastFeedSyncAtMs, &st.LastFeedSyncStatus)
	return st, nil
}

// --- Dual-Node Active-Active Cluster Replication Helpers ---

type ReplicatedEnrollmentToken struct {
	CodeHash        string `json:"code_hash"`
	Label           string `json:"label"`
	AndroidRedeemed int    `json:"android_redeemed"`
	IOSRedeemed     int    `json:"ios_redeemed"`
	CreatedAtMs     int64  `json:"created_at_ms"`
	ExpiresAtMs     int64  `json:"expires_at_ms"`
}

type RevokedCredentialRow struct {
	CredentialFP string `json:"credential_fp"`
	DeviceID     string `json:"device_id"`
	RevokedAtMs  int64  `json:"revoked_at_ms"`
}

type ReplicatedSMSRow struct {
	MsgID         string `json:"msg_id"`
	DedupKey      string `json:"dedup_key"`
	Direction     string `json:"direction"`
	SubID         int32  `json:"sub_id"`
	SlotIndex     int32  `json:"slot_index"`
	SimLabel      string `json:"sim_label"`
	PeerNumber    string `json:"peer_number"`
	Body          string `json:"body"`
	IsFlash       int    `json:"is_flash"`
	Status        int32  `json:"status"`
	ErrorCode     int32  `json:"error_code"`
	ErrorDetail   string `json:"error_detail"`
	AckedByIOS    int    `json:"acked_by_ios"`
	SentToAndroid int    `json:"sent_to_android"`
	TimestampMs   int64  `json:"timestamp_ms"`
	UpdatedAtMs   int64  `json:"updated_at_ms"`
}

type ClusterSyncSnapshot struct {
	EnrollmentTokens   []ReplicatedEnrollmentToken `json:"enrollment_tokens,omitempty"`
	PairedDevices      []PairedDevice              `json:"paired_devices,omitempty"`
	RevokedCredentials []RevokedCredentialRow      `json:"revoked_credentials,omitempty"`
	PushRegistrations  []PushRegistration          `json:"push_registrations,omitempty"`
	RecentSMS          []ReplicatedSMSRow          `json:"recent_sms,omitempty"`
	RecentCallsProto   [][]byte                    `json:"recent_calls_proto,omitempty"`
	ShieldPolicyProto  []byte                      `json:"shield_policy_proto,omitempty"`
	DeviceStatusProto  []byte                      `json:"device_status_proto,omitempty"`
	SpamIntel          []SpamIntelRecord           `json:"spam_intel,omitempty"`
}

// ExportClusterSyncSnapshot captures durable state for Active-Active CN <-> Global catch-up upon peer trunk connect.
func (s *Store) ExportClusterSyncSnapshot(ctx context.Context) (*ClusterSyncSnapshot, error) {
	nowMs := time.Now().UnixMilli()
	snap := &ClusterSyncSnapshot{}

	if tokRows, err := s.db.QueryContext(ctx, `
SELECT code_hash, label, android_redeemed, ios_redeemed, created_at_ms, expires_at_ms
FROM enrollment_tokens WHERE expires_at_ms > ?`, nowMs); err == nil {
		for tokRows.Next() {
			var t ReplicatedEnrollmentToken
			if tokRows.Scan(&t.CodeHash, &t.Label, &t.AndroidRedeemed, &t.IOSRedeemed, &t.CreatedAtMs, &t.ExpiresAtMs) == nil {
				snap.EnrollmentTokens = append(snap.EnrollmentTokens, t)
			}
		}
		_ = tokRows.Close()
	}

	if devs, err := s.ListPairedDevices(ctx); err == nil {
		snap.PairedDevices = devs
	}

	if revRows, err := s.db.QueryContext(ctx, `SELECT credential_fp, device_id, revoked_at_ms FROM revoked_credentials`); err == nil {
		for revRows.Next() {
			var r RevokedCredentialRow
			if revRows.Scan(&r.CredentialFP, &r.DeviceID, &r.RevokedAtMs) == nil {
				snap.RevokedCredentials = append(snap.RevokedCredentials, r)
			}
		}
		_ = revRows.Close()
	}

	if regs, err := s.ListPushRegistrations(ctx); err == nil {
		snap.PushRegistrations = regs
	}

	if smsRows, err := s.db.QueryContext(ctx, `
SELECT msg_id, dedup_key, direction, sub_id, slot_index, sim_label, peer_number, body,
       is_flash, status, error_code, error_detail, acked_by_ios, sent_to_android, timestamp_ms, updated_at_ms
FROM sms_messages ORDER BY timestamp_ms DESC LIMIT 300`); err == nil {
		for smsRows.Next() {
			var m ReplicatedSMSRow
			if smsRows.Scan(
				&m.MsgID, &m.DedupKey, &m.Direction, &m.SubID, &m.SlotIndex, &m.SimLabel,
				&m.PeerNumber, &m.Body, &m.IsFlash, &m.Status, &m.ErrorCode, &m.ErrorDetail,
				&m.AckedByIOS, &m.SentToAndroid, &m.TimestampMs, &m.UpdatedAtMs,
			) == nil {
				snap.RecentSMS = append(snap.RecentSMS, m)
			}
		}
		_ = smsRows.Close()
	}

	if calls, err := s.ListRecentCalls(ctx, 0, 150); err == nil {
		for _, c := range calls {
			if b, mErr := proto.Marshal(c); mErr == nil {
				snap.RecentCallsProto = append(snap.RecentCallsProto, b)
			}
		}
	}

	if pol, err := s.LoadCallShieldPolicy(ctx); err == nil && pol != nil && pol.UpdatedAtMs > 0 {
		if b, mErr := proto.Marshal(pol); mErr == nil {
			snap.ShieldPolicyProto = b
		}
	}

	if st, err := s.LoadLatestDeviceStatus(ctx); err == nil && st != nil {
		if b, mErr := proto.Marshal(st); mErr == nil {
			snap.DeviceStatusProto = b
		}
	}

	if intelRows, err := s.db.QueryContext(ctx, `
SELECT pattern, is_prefix, category, label, source, feed_url, hit_count, updated_at_ms, expires_at_ms
FROM spam_intelligence
WHERE source != 'remote_feed' AND (expires_at_ms = 0 OR expires_at_ms > ?)
ORDER BY updated_at_ms DESC LIMIT 1000`, nowMs); err == nil {
		for intelRows.Next() {
			var rec SpamIntelRecord
			var prefInt int
			if intelRows.Scan(&rec.Pattern, &prefInt, &rec.Category, &rec.Label, &rec.Source, &rec.FeedURL, &rec.HitCount, &rec.UpdatedAtMs, &rec.ExpiresAtMs) == nil {
				rec.IsPrefix = prefInt != 0
				snap.SpamIntel = append(snap.SpamIntel, rec)
			}
		}
		_ = intelRows.Close()
	}

	return snap, nil
}

// ApplyClusterSyncSnapshot idempotently merges a remote peer node's state snapshot into local SQLite.
func (s *Store) ApplyClusterSyncSnapshot(ctx context.Context, snap *ClusterSyncSnapshot) (*bridgev1.CallShieldPolicy, error) {
	if snap == nil {
		return nil, nil
	}

	s.mu.Lock()
	tx, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		s.mu.Unlock()
		return nil, err
	}

	for _, t := range snap.EnrollmentTokens {
		if t.CodeHash == "" {
			continue
		}
		_, _ = tx.ExecContext(ctx, `
INSERT INTO enrollment_tokens (code_hash, label, android_redeemed, ios_redeemed, created_at_ms, expires_at_ms)
VALUES (?, ?, ?, ?, ?, ?)
ON CONFLICT(code_hash) DO UPDATE SET
	android_redeemed = MAX(enrollment_tokens.android_redeemed, excluded.android_redeemed),
	ios_redeemed = MAX(enrollment_tokens.ios_redeemed, excluded.ios_redeemed),
	expires_at_ms = MAX(enrollment_tokens.expires_at_ms, excluded.expires_at_ms)`,
			t.CodeHash, t.Label, t.AndroidRedeemed, t.IOSRedeemed, t.CreatedAtMs, t.ExpiresAtMs)
	}

	for _, d := range snap.PairedDevices {
		if d.DeviceID == "" {
			continue
		}
		revInt := 0
		if d.Revoked {
			revInt = 1
		}
		_, _ = tx.ExecContext(ctx, `
INSERT INTO paired_devices (device_id, role, auth_mode, credential_fp, paired_at_ms, last_seen_ms, last_ip, revoked)
VALUES (?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(device_id) DO UPDATE SET
	credential_fp = CASE WHEN excluded.last_seen_ms >= paired_devices.last_seen_ms AND excluded.credential_fp != '' THEN excluded.credential_fp ELSE paired_devices.credential_fp END,
	revoked = CASE WHEN excluded.last_seen_ms >= paired_devices.last_seen_ms THEN excluded.revoked ELSE paired_devices.revoked END,
	last_seen_ms = MAX(paired_devices.last_seen_ms, excluded.last_seen_ms),
	last_ip = CASE WHEN excluded.last_seen_ms >= paired_devices.last_seen_ms AND excluded.last_ip != '' THEN excluded.last_ip ELSE paired_devices.last_ip END`,
			d.DeviceID, d.Role, d.AuthMode, d.CredentialFP, d.PairedAtMs, d.LastSeenMs, d.LastIP, revInt)
	}

	for _, r := range snap.RevokedCredentials {
		if r.CredentialFP == "" {
			continue
		}
		_, _ = tx.ExecContext(ctx, `
INSERT OR IGNORE INTO revoked_credentials (credential_fp, device_id, revoked_at_ms)
VALUES (?, ?, ?)`, r.CredentialFP, r.DeviceID, r.RevokedAtMs)
	}

	for _, reg := range snap.PushRegistrations {
		if reg.DeviceID == "" {
			continue
		}
		sb := 0
		if reg.Sandbox {
			sb = 1
		}
		_, _ = tx.ExecContext(ctx, `
INSERT INTO push_registrations (device_id, voip_push_token, alert_push_token, bundle_id, call_ui_mode, sandbox, updated_at_ms)
VALUES (?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(device_id) DO UPDATE SET
	voip_push_token = CASE WHEN excluded.updated_at_ms >= push_registrations.updated_at_ms AND excluded.voip_push_token != '' THEN excluded.voip_push_token ELSE push_registrations.voip_push_token END,
	alert_push_token = CASE WHEN excluded.updated_at_ms >= push_registrations.updated_at_ms AND excluded.alert_push_token != '' THEN excluded.alert_push_token ELSE push_registrations.alert_push_token END,
	bundle_id = CASE WHEN excluded.bundle_id != '' THEN excluded.bundle_id ELSE push_registrations.bundle_id END,
	call_ui_mode = CASE WHEN excluded.call_ui_mode != '' THEN excluded.call_ui_mode ELSE push_registrations.call_ui_mode END,
	sandbox = CASE WHEN excluded.updated_at_ms >= push_registrations.updated_at_ms THEN excluded.sandbox ELSE push_registrations.sandbox END,
	updated_at_ms = MAX(push_registrations.updated_at_ms, excluded.updated_at_ms)`,
			reg.DeviceID, reg.VoIPPushToken, reg.AlertPushToken, reg.BundleID, reg.CallUIMode, sb, reg.UpdatedAtMs)
	}

	// The peer may still hold push tokens of a device revoked on this node (or vice versa); never resurrect them.
	_, _ = tx.ExecContext(ctx, deleteRevokedPushRegistrations)

	for _, m := range snap.RecentSMS {
		if m.MsgID == "" {
			continue
		}
		_, _ = tx.ExecContext(ctx, `
INSERT INTO sms_messages (
	msg_id, dedup_key, direction, sub_id, slot_index, sim_label, peer_number, body,
	is_flash, status, error_code, error_detail, acked_by_ios, sent_to_android, timestamp_ms, updated_at_ms
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(msg_id) DO UPDATE SET
	acked_by_ios = MAX(sms_messages.acked_by_ios, excluded.acked_by_ios),
	sent_to_android = MAX(sms_messages.sent_to_android, excluded.sent_to_android),
	status = CASE WHEN excluded.updated_at_ms >= sms_messages.updated_at_ms THEN excluded.status ELSE sms_messages.status END,
	error_code = CASE WHEN excluded.updated_at_ms >= sms_messages.updated_at_ms THEN excluded.error_code ELSE sms_messages.error_code END,
	error_detail = CASE WHEN excluded.updated_at_ms >= sms_messages.updated_at_ms AND excluded.error_detail != '' THEN excluded.error_detail ELSE sms_messages.error_detail END,
	updated_at_ms = MAX(sms_messages.updated_at_ms, excluded.updated_at_ms)`,
			m.MsgID, m.DedupKey, m.Direction, m.SubID, m.SlotIndex, m.SimLabel, m.PeerNumber, m.Body,
			m.IsFlash, m.Status, m.ErrorCode, m.ErrorDetail, m.AckedByIOS, m.SentToAndroid, m.TimestampMs, m.UpdatedAtMs)
	}

	_ = tx.Commit()
	s.mu.Unlock()

	for _, rawCall := range snap.RecentCallsProto {
		entry := &bridgev1.CallLogEntry{}
		if proto.Unmarshal(rawCall, entry) == nil && entry.CallId != "" {
			_ = s.UpsertCallLog(ctx, entry)
		}
	}

	if len(snap.DeviceStatusProto) > 0 {
		if cur, _ := s.LoadLatestDeviceStatus(ctx); cur == nil {
			st := &bridgev1.SimStatusSync{}
			if proto.Unmarshal(snap.DeviceStatusProto, st) == nil {
				_ = s.SaveDeviceStatus(ctx, st)
			}
		}
	}

	var updatedShieldPolicy *bridgev1.CallShieldPolicy
	if len(snap.ShieldPolicyProto) > 0 {
		remotePol := &bridgev1.CallShieldPolicy{}
		if proto.Unmarshal(snap.ShieldPolicyProto, remotePol) == nil && remotePol.UpdatedAtMs > 0 {
			localPol, _ := s.LoadCallShieldPolicy(ctx)
			if localPol == nil || remotePol.UpdatedAtMs > localPol.UpdatedAtMs {
				_ = s.SaveCallShieldPolicy(ctx, remotePol)
				updatedShieldPolicy = remotePol
			}
		}
	}

	if len(snap.SpamIntel) > 0 {
		_, _ = s.UpsertFederatedSpamIntel(ctx, snap.SpamIntel, 90*24*3600*1000)
	}

	return updatedShieldPolicy, nil
}
