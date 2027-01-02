package diagnostics

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func exportRows(t *testing.T, dir, trace string) []map[string]any {
	t.Helper()
	var out bytes.Buffer
	if err := Export(&out, dir, trace); err != nil {
		t.Fatal(err)
	}
	var rows []map[string]any
	for line := range strings.Lines(out.String()) {
		var row map[string]any
		if err := json.Unmarshal([]byte(line), &row); err != nil {
			t.Fatal(err)
		}
		rows = append(rows, row)
	}
	return rows
}

func TestExportRecentAndFiltered(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "data #1")
	r := openRecorder(t, dir, "global")
	if got := exportRows(t, dir, ""); len(got) != 0 {
		t.Fatalf("new database returned %d rows", len(got))
	}
	now := time.Now().UnixMilli()
	trace := Trace("private-call-id")
	var batch []pending
	for i := range 21 {
		batch = append(batch, pending{now, Trace(fmt.Sprint(i)), "unrelated", true})
	}
	// Insertion order breaks timestamp ties, but must not override time.
	batch = append(batch,
		pending{now + 5, trace, "end", nil},
		pending{now, trace, "start", struct {
			Quality int `json:"quality"`
		}{42}},
		pending{now, trace, "connected", true},
	)
	if err := r.save(batch); err != nil {
		t.Fatal(err)
	}
	// Export must work alongside the running writer.
	overview := exportRows(t, dir, "")
	if len(overview) != 20 || overview[0]["trace"] != trace || overview[1]["trace"] != Trace("20") ||
		overview[19]["trace"] != Trace("2") || overview[0]["events"] != float64(3) ||
		overview[0]["first_ms"] != float64(now) || overview[0]["last_ms"] != float64(now+5) {
		t.Fatalf("unexpected recent calls: %+v", overview)
	}
	for _, row := range overview {
		if len(row) != 4 || row["event"] != nil || row["data"] != nil {
			t.Fatalf("index disclosed event details: %+v", row)
		}
	}
	r.Close()
	rows := exportRows(t, dir, trace)
	if len(rows) != 3 {
		t.Fatalf("filtered export returned %d rows", len(rows))
	}
	for i, want := range []string{"start", "connected", "end"} {
		row := rows[i]
		if len(row) != 6 || row["trace"] != trace || row["event"] != want ||
			row["source"] != "relay" || row["region"] != "global" {
			t.Fatalf("unexpected event %d: %+v", i, row)
		}
	}
	data, ok := rows[0]["data"].(map[string]any)
	if !ok || data["quality"] != float64(42) || rows[1]["data"] != true || rows[2]["data"] != nil {
		t.Fatal("export did not retain JSON data types")
	}
}

type failedWriter struct{}

func (failedWriter) Write([]byte) (int, error) { return 0, io.ErrClosedPipe }

func TestExportErrors(t *testing.T) {
	dir := t.TempDir()
	if err := Export(io.Discard, dir, ""); err == nil {
		t.Fatal("expected missing database error")
	}
	if _, err := os.Stat(filepath.Join(dir, "diagnostics")); !os.IsNotExist(err) {
		t.Fatal("read-only export created storage")
	}
	r := openRecorder(t, dir, "cn")
	trace := Trace("abc")
	if err := r.save([]pending{{time.Now().UnixMilli(), trace, "start", 1}}); err != nil {
		t.Fatal(err)
	}
	for _, invalid := range []string{"abc", trace[:23], trace + "0", strings.ToUpper(trace), "z" + trace[1:]} {
		var out bytes.Buffer
		if err := Export(&out, dir, invalid); err == nil || !strings.Contains(err.Error(), "lowercase hex") || out.Len() != 0 {
			t.Fatalf("expected validation error for %q, got %v", invalid, err)
		}
	}
	if err := Export(io.Discard, dir, Trace("missing")); err == nil || !strings.Contains(err.Error(), "no retained events") {
		t.Fatalf("expected missing trace error, got %v", err)
	}
	for _, filter := range []string{"", trace} {
		if err := Export(failedWriter{}, dir, filter); !errors.Is(err, io.ErrClosedPipe) {
			t.Fatalf("lost output error: %v", err)
		}
	}
	if _, err := r.db.Exec("UPDATE events SET data='{'"); err != nil {
		t.Fatal(err)
	}
	var out bytes.Buffer
	if err := Export(&out, dir, trace); err == nil || out.Len() != 0 {
		t.Fatal("export accepted invalid JSON data")
	}
}
