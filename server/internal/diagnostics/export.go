package diagnostics

import (
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"strings"
)

// Export is local and read only. An empty trace lists recent calls, without
// opening the primary call log or exposing a new HTTP endpoint.
func Export(w io.Writer, dataDir, trace string) error {
	if trace != "" {
		if _, err := hex.DecodeString(trace); err != nil || len(trace) != 24 || strings.ToLower(trace) != trace {
			return errors.New("expected a 24-character lowercase hex trace")
		}
	}
	dsn, err := dbURL(dataDir, "ro")
	if err != nil {
		return err
	}
	db, err := sql.Open("sqlite", dsn)
	if err != nil {
		return err
	}
	defer db.Close()
	var rows *sql.Rows
	if trace == "" {
		rows, err = db.Query("SELECT trace, MIN(ts_ms), MAX(ts_ms), COUNT(*) FROM events GROUP BY trace ORDER BY MAX(id) DESC LIMIT 20")
	} else {
		rows, err = db.Query("SELECT ts_ms, region, event, data FROM events WHERE trace=? ORDER BY ts_ms,id", trace)
	}
	if err != nil {
		return err
	}
	defer rows.Close()
	enc := json.NewEncoder(w)
	found := false
	for rows.Next() {
		found = true
		if trace == "" {
			var id string
			var start, end, count int64
			if err = rows.Scan(&id, &start, &end, &count); err != nil {
				return err
			}
			err = enc.Encode(map[string]any{"trace": id, "first_ms": start, "last_ms": end, "events": count})
		} else {
			var ts int64
			var region, event, data string
			if err = rows.Scan(&ts, &region, &event, &data); err != nil {
				return err
			}
			err = enc.Encode(map[string]any{"ts_ms": ts, "trace": trace, "source": "relay", "region": region, "event": event, "data": json.RawMessage(data)})
		}
		if err != nil {
			return err
		}
	}
	if err = rows.Err(); err != nil {
		return err
	}
	if trace != "" && !found {
		return errors.New("no retained events for this trace")
	}
	return nil
}
