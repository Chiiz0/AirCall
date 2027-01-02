package diagnostics

import (
	"bytes"
	"log/slog"
	"math"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

func openRecorder(t *testing.T, dir, region string) *Recorder {
	t.Helper()
	r, err := Open(dir, region, 1, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(r.Close)
	return r
}

func TestTrace(t *testing.T) {
	// Shared test vector for all three platforms. Hash the exact UTF-8 bytes.
	if got := Trace("abc"); got != "ba7816bf8f01cfea414140de" {
		t.Fatalf("Trace(abc) = %q", got)
	}
	if Trace("") != "" || Trace("abc") == Trace("abc ") {
		t.Fatal("empty or non-canonical ID handled incorrectly")
	}
}

func TestDisabledAndInvalidRetention(t *testing.T) {
	dir := t.TempDir()
	r, err := Open(dir, "cn", 0, nil)
	if r != nil || err != nil {
		t.Fatal("zero retention must disable recording")
	}
	r.Record("ignored", "media_summary", nil)
	r.Close()
	status := map[string]any{}
	r.Status(status)
	if len(status) != 1 || status["call_diagnostics_enabled"] != false {
		t.Fatalf("disabled status = %+v", status)
	}
	for _, days := range []int{-1, 366} {
		if recorder, err := Open(dir, "cn", days, nil); err == nil {
			recorder.Close()
			t.Fatalf("accepted %d days", days)
		}
	}
	if _, err := os.Stat(filepath.Join(dir, "diagnostics")); !os.IsNotExist(err) {
		t.Fatal("disabled or invalid configuration created a database directory")
	}
}

func TestRecorderPrivateStorage(t *testing.T) {
	dir := t.TempDir()
	base := filepath.Join(dir, "diagnostics")
	path := filepath.Join(base, "calls.sqlite")
	openRecorder(t, dir, "global").Close()
	for p, mode := range map[string]os.FileMode{base: 0700, path: 0600} {
		if fi, err := os.Stat(p); err != nil || fi.Mode().Perm() != mode {
			t.Fatalf("expected private mode %o for %s", mode, p)
		}
	}
	if err := os.Chmod(base, 0755); err != nil {
		t.Fatal(err)
	}
	if r, err := Open(dir, "cn", 1, nil); err == nil {
		r.Close()
		t.Fatal("accepted public diagnostics directory")
	}
	if err := os.Chmod(base, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(path, path+".bak"); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(path+".bak", path); err != nil {
		t.Fatal(err)
	}
	if r, err := Open(dir, "cn", 1, nil); err == nil {
		r.Close()
		t.Fatal("accepted symlinked database")
	}
}

func TestPruneAgeAndRestart(t *testing.T) {
	dir := t.TempDir()
	r := openRecorder(t, dir, "cn")
	now := time.Now()
	cutoff := now.Add(-24 * time.Hour).UnixMilli()
	trace := Trace("call")
	old := pending{cutoff - 1, trace, "old", nil}
	if err := r.save([]pending{old, {cutoff, trace, "boundary", nil}, {now.UnixMilli(), trace, "recent", nil}}); err != nil {
		t.Fatal(err)
	}
	if err := r.prune(now); err != nil {
		t.Fatal(err)
	}
	var n, oldest int64
	if err := r.db.QueryRow("SELECT COUNT(*), MIN(ts_ms) FROM events").Scan(&n, &oldest); err != nil || n != 2 || oldest != cutoff {
		t.Fatalf("after prune: count=%d oldest=%d err=%v", n, oldest, err)
	}
	if err := r.save([]pending{old}); err != nil {
		t.Fatal(err)
	}
	r.Close()
	r = openRecorder(t, dir, "cn")
	if err := r.db.QueryRow("SELECT MIN(ts_ms) FROM events").Scan(&oldest); err != nil || oldest < cutoff {
		t.Fatalf("after restart: oldest=%d err=%v", oldest, err)
	}
}

func TestRollingRowLimit(t *testing.T) {
	r := openRecorder(t, t.TempDir(), "global")
	// Seed the full window in SQLite rather than racing the bounded write queue.
	_, err := r.db.Exec(`WITH RECURSIVE seq(n) AS (
		VALUES(1) UNION ALL SELECT n+1 FROM seq WHERE n < ?
	) INSERT INTO events(ts_ms,trace,region,event,data) SELECT n,?,'global','sample','{}' FROM seq`,
		rowLimit, Trace("first"))
	if err != nil {
		t.Fatal(err)
	}
	if err := r.save([]pending{{rowLimit + 1, Trace("last"), "end", nil}}); err != nil {
		t.Fatal(err)
	}
	var count, first, last int
	if err := r.db.QueryRow("SELECT COUNT(*),MIN(id),MAX(id) FROM events").Scan(&count, &first, &last); err != nil {
		t.Fatal(err)
	}
	if count != rowLimit || first != 2 || last != rowLimit+1 {
		t.Fatalf("unexpected retained window: count=%d first=%d last=%d", count, first, last)
	}
}

func TestRecordPayloadLimitAndStatus(t *testing.T) {
	dir := t.TempDir()
	r := openRecorder(t, dir, "untrusted-region")
	r.Record("", "missing_id", nil)
	r.Record("abc", "valid", strings.Repeat("a", maxData-2)) // includes JSON quotes
	r.Record("abc", "oversized", strings.Repeat("a", maxData-1))
	r.Record("abc", "invalid", math.NaN())
	r.Close()
	status := map[string]any{}
	r.Status(status)
	if len(status) != 3 || status["call_diagnostics_enabled"] != true ||
		status["call_diagnostics_dropped"] != uint64(2) || status["call_diagnostics_errors"] != uint64(0) {
		t.Fatalf("unexpected status %+v", status)
	}
	var out bytes.Buffer
	if err := Export(&out, dir, Trace("abc")); err != nil {
		t.Fatal(err)
	}
	if bytes.Count(out.Bytes(), []byte("\n")) != 1 || !strings.Contains(out.String(), `"region":"auto"`) ||
		!strings.Contains(out.String(), `"event":"valid"`) {
		t.Fatal("expected only the valid record with a sanitized region")
	}
}

func TestWriterRollbackAndFailureAccounting(t *testing.T) {
	dir := t.TempDir()
	var log bytes.Buffer
	r, err := Open(dir, "cn", 1, slog.New(slog.NewTextHandler(&log, nil)))
	if err != nil {
		t.Fatal(err)
	}
	defer r.Close()
	if _, err := r.db.Exec(`CREATE TRIGGER reject BEFORE INSERT ON events WHEN NEW.event='fail'
		BEGIN SELECT RAISE(ABORT, 'sensitive-db-error'); END`); err != nil {
		t.Fatal(err)
	}
	// A bad data value and a later DB failure in the same batch should
	// count each record just once, even when the first INSERT succeeded.
	batch := []pending{
		{1, Trace("private"), "valid", true},
		{2, Trace("private"), "bad", math.NaN()},
		{3, Trace("private"), "fail", true},
	}
	if err := r.save(batch); err == nil {
		t.Fatal("trigger did not abort transaction")
	}
	r.fail(len(batch))
	r.Record("private", "fail", true)
	r.Close()
	if r.dropped.Load() != 4 || r.errors.Load() != 2 {
		t.Fatalf("failed batch accounting: dropped=%d errors=%d", r.dropped.Load(), r.errors.Load())
	}
	if log.Len() == 0 || strings.Contains(log.String(), "sensitive-db-error") {
		t.Fatalf("unexpected warning %q", log.String())
	}
	var out bytes.Buffer
	if err := Export(&out, dir, ""); err != nil || out.Len() != 0 {
		t.Fatalf("failed batch partially persisted: %v %q", err, out.String())
	}
}

func TestQueueBackpressureAndConcurrentClose(t *testing.T) {
	dir := t.TempDir()
	r := openRecorder(t, dir, "cn")
	// Occupy the sole connection so no writer can finish a batch.
	conn, err := r.db.Conn(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	n := cap(r.queue) + batchSize + 10
	for i := range n {
		r.Record("queue", "sample", i)
	}
	if dropped := int(r.dropped.Load()); dropped < 10 || dropped > n-cap(r.queue) {
		t.Fatalf("unexpected queue drops: %d", dropped)
	}
	if err := conn.Close(); err != nil {
		t.Fatal(err)
	}
	start := make(chan struct{})
	var wg sync.WaitGroup
	for range 8 {
		wg.Go(func() {
			<-start
			for i := range 100 {
				r.Record("queue", "race", i)
				r.Status(map[string]any{})
			}
		})
		wg.Go(func() { <-start; r.Close() })
	}
	close(start)
	wg.Wait()
	r.Record("queue", "after_close", nil)
	r.Close()
	var out bytes.Buffer
	if err := Export(&out, dir, Trace("queue")); err != nil {
		t.Fatal(err)
	}
	if got := strings.Count(out.String(), `"event":"sample"`); got < cap(r.queue) ||
		strings.Contains(out.String(), "after_close") || r.errors.Load() != 0 {
		t.Fatalf("close did not drain accepted events: got %d, errors %d", got, r.errors.Load())
	}
}
