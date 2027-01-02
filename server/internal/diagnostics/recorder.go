// Package diagnostics keeps bounded, node-local call timelines separate
// from the replicated call history and SMS database. Only explicitly selected
// scalar measurements and enum values may enter this recorder.
package diagnostics

import (
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"log/slog"
	"net/url"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"time"

	_ "modernc.org/sqlite"
)

const (
	rowLimit  = 72_000
	maxData   = 4096
	batchSize = 64
)

// Trace must match the mobile implementations byte-for-byte. Never include
// the underlying call ID, device IDs, phone numbers or media in exports.
func Trace(callID string) string {
	if callID == "" {
		return ""
	}
	d := sha256.Sum256([]byte(callID))
	return hex.EncodeToString(d[:12])
}

type pending struct {
	at           int64
	trace, event string
	data         any
}

type Recorder struct {
	db      *sql.DB
	log     *slog.Logger
	region  string
	keep    time.Duration
	queue   chan pending
	mu      sync.RWMutex
	closed  bool
	done    chan struct{}
	dropped atomic.Uint64
	errors  atomic.Uint64
}

func dbURL(dataDir, mode string) (string, error) {
	p, err := filepath.Abs(filepath.Join(dataDir, "diagnostics", "calls.sqlite"))
	if err != nil {
		return "", err
	}
	u := url.URL{Scheme: "file", Path: filepath.ToSlash(p), RawQuery: "mode=" + mode}
	return u.String(), nil
}

// The caller treats failure as a diagnostics outage, never a call outage.
func Open(dataDir, region string, days int, log *slog.Logger) (*Recorder, error) {
	if days == 0 {
		return nil, nil
	}
	if log == nil {
		log = slog.Default()
	}
	if days < 0 || days > 365 {
		return nil, errors.New("diagnostic retention must be 0..365 days")
	}
	if region != "cn" && region != "global" {
		region = "auto"
	}
	dir := filepath.Join(dataDir, "diagnostics")
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, err
	}
	info, err := os.Lstat(dir)
	if err != nil || !info.IsDir() || info.Mode().Perm()&0077 != 0 {
		return nil, errors.New("diagnostics directory must be private")
	}
	path := filepath.Join(dir, "calls.sqlite")
	if fi, e := os.Lstat(path); e == nil && !fi.Mode().IsRegular() {
		return nil, errors.New("diagnostics database must be a regular file")
	}
	f, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return nil, err
	}
	if err = f.Chmod(0600); err != nil {
		f.Close()
		return nil, err
	}
	if err = f.Close(); err != nil {
		return nil, err
	}
	dsn, err := dbURL(dataDir, "rw")
	if err != nil {
		return nil, err
	}
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	r := &Recorder{db: db, log: log, region: region, keep: time.Duration(days) * 24 * time.Hour, queue: make(chan pending, 512), done: make(chan struct{})}
	_, err = db.Exec(`
	PRAGMA busy_timeout=500;
	PRAGMA journal_mode=WAL;
	PRAGMA synchronous=NORMAL;
	PRAGMA secure_delete=ON;
	PRAGMA journal_size_limit=4194304;
	CREATE TABLE IF NOT EXISTS events (
		id INTEGER PRIMARY KEY, ts_ms INTEGER NOT NULL, trace TEXT NOT NULL,
		region TEXT NOT NULL, event TEXT NOT NULL, data TEXT NOT NULL
	);
	CREATE INDEX IF NOT EXISTS events_trace ON events(trace,id);
	CREATE INDEX IF NOT EXISTS events_time ON events(ts_ms);
	`)
	if err == nil {
		err = r.prune(time.Now())
	}
	if err != nil {
		db.Close()
		return nil, err
	}
	go r.run()
	return r, nil
}

// Record accepts an immutable snapshot, never a protobuf or a live session.
// Only the writer goroutine serializes data or touches SQLite.
func (r *Recorder) Record(callID, event string, data any) {
	if r == nil || callID == "" {
		return
	}
	entry := pending{time.Now().UnixMilli(), Trace(callID), event, data}
	r.mu.RLock()
	defer r.mu.RUnlock()
	if r.closed {
		return
	}
	select {
	case r.queue <- entry:
	default:
		r.dropped.Add(1)
	}
}

// No identifiers, paths, or query interface on the network.
func (r *Recorder) Status(status map[string]any) {
	status["call_diagnostics_enabled"] = r != nil
	if r == nil {
		return
	}
	status["call_diagnostics_dropped"] = r.dropped.Load()
	status["call_diagnostics_errors"] = r.errors.Load()
}

func (r *Recorder) Close() {
	if r == nil {
		return
	}
	r.mu.Lock()
	if !r.closed {
		r.closed = true
		close(r.queue)
	}
	r.mu.Unlock()
	<-r.done
}

func (r *Recorder) prune(now time.Time) error {
	_, err := r.db.Exec("DELETE FROM events WHERE ts_ms < ?", now.Add(-r.keep).UnixMilli())
	return err
}

func (r *Recorder) run() {
	defer close(r.done)
	defer r.db.Close()
	maintenance := time.NewTicker(time.Hour)
	defer maintenance.Stop()
	batch := make([]pending, 0, batchSize)
	for {
		select {
		case <-maintenance.C:
			if r.prune(time.Now()) != nil {
				r.fail(0)
			}
		case p, ok := <-r.queue:
			if !ok {
				return
			}
			batch = append(batch[:0], p)
		drain:
			for len(batch) < batchSize {
				select {
				case p, ok := <-r.queue:
					if !ok {
						break drain
					}
					batch = append(batch, p)
				default:
					break drain
				}
			}
			if r.save(batch) != nil {
				r.fail(len(batch))
			}
			clear(batch)
		}
	}
}

func (r *Recorder) fail(n int) {
	r.dropped.Add(uint64(n))
	count := r.errors.Add(1)
	if count == 1 || count%100 == 0 {
		r.log.Warn("Call diagnostics storage unavailable", "failures", count)
	}
}

func (r *Recorder) save(batch []pending) error {
	tx, err := r.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	stmt, err := tx.Prepare("INSERT INTO events(ts_ms,trace,region,event,data) VALUES(?,?,?,?,?)")
	if err != nil {
		return err
	}
	defer stmt.Close()
	var skipped uint64
	for _, p := range batch {
		data, err := json.Marshal(p.data)
		if err != nil || len(data) > maxData {
			skipped++
			continue
		}
		if _, err = stmt.Exec(p.at, p.trace, r.region, p.event, string(data)); err != nil {
			return err
		}
	}
	if _, err = tx.Exec("DELETE FROM events WHERE id <= (SELECT MAX(id) FROM events) - ?", rowLimit); err != nil {
		return err
	}
	// On rollback run counts the entire batch, including skipped values.
	if err := tx.Commit(); err != nil {
		return err
	}
	if skipped != 0 {
		r.dropped.Add(skipped)
	}
	return nil
}
