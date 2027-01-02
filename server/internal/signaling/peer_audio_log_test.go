package signaling

import (
	"bytes"
	"encoding/json"
	"log/slog"
	"testing"
	"time"

	"github.com/cellbridge/server/internal/diagnostics"
	"github.com/quic-go/quic-go"
)

func TestPeerAudioIntervalLogs(t *testing.T) {
	var out bytes.Buffer
	log := slog.New(slog.NewJSONHandler(&out, nil))
	start := time.Now()
	dir := t.TempDir()
	recorder, err := diagnostics.Open(dir, "cn", 7, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer recorder.Close()
	w := peerAudioLog{start: start, last: start, initial: true, recorder: recorder}
	q := &peerQUIC{health: peerQUICHealth{state: "ready", lastGood: start, probeSent: 20, probeReceived: 20}}
	for i := 20; i > 0; i-- {
		q.metrics.observeRTT(time.Duration(i) * time.Millisecond)
	}
	q.metrics.observePackets(quic.ConnectionStats{PacketsSent: 104, PacketsLost: 3}, quic.ConnectionStats{PacketsSent: 4, PacketsLost: 1})
	w.record(log, q, start.Add(500*time.Millisecond), "", false)
	w.record(log, q, start.Add(15*time.Second), "", false)
	w.record(log, q, start.Add(16*time.Second), "test", false)
	q.health.degrade(start.Add(17*time.Second), "probe timeout")
	w.record(log, q, start.Add(17*time.Second), "test", false)
	q.health.probeSent++
	w.record(log, q, start.Add(46*time.Second), "test", false)
	w.record(log, q, start.Add(47*time.Second), "test", true)
	events := []map[string]any{
		{"msg": "Peer audio path changed", "transport": "quic", "reason": "probe success"},
		{"msg": "Peer audio interval", "active": false, "duration_ms": 15000.0, "quic_ready_ms": 14500.0, "probe_sent": 20.0, "rtt_samples": 20.0, "rtt_sum_ms": 210.0, "rtt_p95_ms": 19.0, "rtt_max_ms": 20.0, "quic_packets_sent": 100.0, "quic_packets_lost": 2.0},
		{"msg": "Peer audio interval", "duration_ms": 1000.0, "quic_ready_ms": 1000.0, "probe_sent": 0.0, "rtt_samples": 0.0, "quic_packets_sent": 0.0},
		{"msg": "Peer audio path changed", "transport": "wss", "reason": "probe timeout", "active": true},
		{"msg": "Peer audio interval", "active": true, "duration_ms": 30000.0, "quic_ready_ms": 1000.0, "fallbacks": 1.0, "probe_sent": 1.0},
		{"msg": "Peer audio interval", "duration_ms": 1000.0, "quic_ready_ms": 0.0, "fallbacks": 0.0},
	}
	recorder.Close()
	var retained bytes.Buffer
	if err := diagnostics.Export(&retained, dir, diagnostics.Trace("test")); err != nil {
		t.Fatal(err)
	}
	if bytes.Count(retained.Bytes(), []byte(`"event":"peer_interval"`)) != 2 || !bytes.Contains(retained.Bytes(), []byte(`"event":"peer_path"`)) || bytes.Contains(retained.Bytes(), []byte(`"duration_ms":15000`)) {
		t.Fatalf("lost active path switch or included idle metrics: %s", retained.String())
	}
	decoder := json.NewDecoder(&out)
	for i, want := range events {
		var got map[string]any
		if err := decoder.Decode(&got); err != nil {
			t.Fatalf("event %d: %v", i, err)
		}
		for k, v := range want {
			if got[k] != v {
				t.Fatalf("event %d: want %s=%v, got %+v", i, k, v, got)
			}
		}
	}
	if decoder.More() {
		t.Fatal("unexpected extra events")
	}
}
