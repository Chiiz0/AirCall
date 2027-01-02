package signaling

import (
	"log/slog"
	"slices"
	"time"

	"github.com/cellbridge/server/internal/diagnostics"
	"github.com/quic-go/quic-go"
)

// One bounded window per WSS peer, including any QUIC reconnects. No call
// IDs, media payloads, addresses, credentials or per-packet logs.
type peerQUICMetrics struct {
	rttMS []int64
	sent  uint64
	lost  int64
}

func (m *peerQUICMetrics) observeRTT(d time.Duration) {
	// At most 10 samples/sec, normally 300 samples per interval.
	if len(m.rttMS) < 4096 {
		m.rttMS = append(m.rttMS, max(1, d.Round(time.Millisecond).Milliseconds()))
	}
}

func (m *peerQUICMetrics) observePackets(stats, prev quic.ConnectionStats) {
	m.sent += stats.PacketsSent - prev.PacketsSent
	// A later ACK can correct a prior loss estimate.
	m.lost += int64(stats.PacketsLost) - int64(prev.PacketsLost)
}

type peerAudioLog struct {
	start, last time.Time
	ready       bool
	callID      string
	recorder    *diagnostics.Recorder
	readyFor    time.Duration
	previous    peerQUICHealth
	initial     bool
}

func (h *Hub) monitorPeerAudio(p *clusterPeerConn) {
	now := time.Now()
	w := peerAudioLog{start: now, last: now, callID: h.crossNodeCallID(), recorder: h.cfg.Diagnostics, initial: true}
	t := time.NewTicker(peerProbeInterval)
	defer t.Stop()
	for {
		select {
		case <-p.closedCh:
			w.record(h.log, p.quic, time.Now(), w.callID, true)
			return
		case <-t.C:
			w.record(h.log, p.quic, time.Now(), h.crossNodeCallID(), false)
		}
	}
}

// Only this observer logs. In particular neither the RTP writer nor QUIC
// receive pump waits on the journal, sorting, or a network statistics read.
func (w *peerAudioLog) record(log *slog.Logger, q *peerQUIC, now time.Time, callID string, closed bool) {
	interval := 5 * time.Minute
	if w.callID != "" {
		interval = 30 * time.Second
	}
	if w.initial {
		interval = 15 * time.Second
	}
	flush := closed || callID != w.callID || now.Sub(w.start) >= interval
	q.mu.Lock()
	m := q.health
	var metrics peerQUICMetrics
	if flush {
		metrics, q.metrics = q.metrics, peerQUICMetrics{}
	}
	q.mu.Unlock()

	if w.ready {
		w.readyFor += now.Sub(w.last)
	}
	w.last = now
	if !closed && w.ready != (m.state == "ready") {
		w.ready = m.state == "ready"
		path, reason := "wss", m.reason
		if w.ready {
			path, reason = "quic", "probe success"
		} else if reason == "" {
			reason = "QUIC unavailable"
		}
		rtt := m.rtt.Round(time.Millisecond).Milliseconds()
		w.recorder.Record(callID, "peer_path", map[string]any{"transport": path, "reason": reason, "rtt_ms": rtt, "fallbacks": m.fallbacks})
		log.Info("Peer audio path changed", "trace", diagnostics.Trace(callID), "transport", path, "reason", reason, "active", callID != "",
			"rtt_ms", rtt, "fallbacks", m.fallbacks)
	}
	if !flush {
		return
	}
	var sum, p95, peak int64
	samples := metrics.rttMS
	if n := len(samples); n > 0 {
		slices.Sort(samples)
		for _, v := range samples {
			sum += v
		}
		p95 = samples[(n*95-1)/100]
		peak = samples[n-1]
	}
	duration := now.Sub(w.start).Milliseconds()
	if duration > 0 {
		if w.callID != "" {
			w.recorder.Record(w.callID, "peer_interval", map[string]any{
				"duration_ms": duration, "quic_ready_ms": w.readyFor.Milliseconds(),
				"state": m.state, "reason": m.reason, "fallbacks": m.fallbacks - w.previous.fallbacks,
				"probe_sent": m.probeSent - w.previous.probeSent, "probe_received": m.probeReceived - w.previous.probeReceived,
				"rtt_samples": len(samples), "rtt_sum_ms": sum, "rtt_p95_ms": p95, "rtt_max_ms": peak,
				"quic_packets_sent": metrics.sent, "quic_packets_lost": max(0, metrics.lost)})
		}
		log.Info("Peer audio interval", "trace", diagnostics.Trace(w.callID), "active", w.callID != "", "duration_ms", duration, "quic_ready_ms", w.readyFor.Milliseconds(),
			"state", m.state, "reason", m.reason, "fallbacks", m.fallbacks-w.previous.fallbacks,
			"probe_sent", m.probeSent-w.previous.probeSent, "probe_received", m.probeReceived-w.previous.probeReceived,
			"rtt_samples", len(samples), "rtt_sum_ms", sum, "rtt_p95_ms", p95, "rtt_max_ms", peak,
			"quic_packets_sent", metrics.sent, "quic_packets_lost", max(0, metrics.lost))
	}
	w.initial = false
	w.callID = callID
	w.start = now
	w.readyFor = 0
	w.previous = m
}
