package media

import (
	"sync"
	"sync/atomic"
	"time"

	"github.com/pion/rtp"
	"github.com/pion/webrtc/v4"
)

// Never retain a candidate, its address, or its SDP. Local is the bridge,
// remote is the client. A selected remote relay confirms client TURN use,
// whereas a peer-reflexive candidate need not reveal the actual client path.
type icePairEvent struct {
	Leg            string `json:"leg"`
	ElapsedMs      int64  `json:"elapsed_ms"`
	LocalType      string `json:"local_type"`
	LocalProtocol  string `json:"local_protocol"`
	RemoteType     string `json:"remote_type"`
	RemoteProtocol string `json:"remote_protocol"`
}

type mediaDiagnostics struct {
	start        time.Time
	emit         func(callID, event string, data any)
	android, ios legDiagnostics
}

type legDiagnostics struct {
	lastPair         atomic.Pointer[icePairEvent]
	pairSelections   atomic.Uint64
	clientRelaySeen  atomic.Bool
	iceAddErrors     atomic.Uint64
	received         atomic.Uint64
	firstMs, lastMs  atomic.Int64
	maxGap           atomic.Pointer[rtpGap]
	maxLag           atomic.Pointer[rtpLag]
	maxLagStep       atomic.Pointer[rtpLag]
	longGapMu        sync.Mutex
	longGaps         longRTPGaps
	readErrors       atomic.Uint64
	writeAttempts    atomic.Uint64
	writesBeforePair atomic.Uint64
	writeErrors      atomic.Uint64
}

func (d *mediaDiagnostics) leg(leg Leg) *legDiagnostics {
	if leg == LegAndroid {
		return &d.android
	}
	return &d.ios
}

func (s *BridgeSession) observeICE(leg Leg, sender *webrtc.RTPSender) {
	dtls := sender.Transport()
	if dtls == nil || dtls.ICETransport() == nil {
		return
	}
	dtls.ICETransport().OnSelectedCandidatePairChange(func(pair *webrtc.ICECandidatePair) {
		s.recordPair(leg, pair)
	})
}

func candidateType(t webrtc.ICECandidateType) string {
	switch t {
	case webrtc.ICECandidateTypeHost, webrtc.ICECandidateTypeSrflx,
		webrtc.ICECandidateTypePrflx, webrtc.ICECandidateTypeRelay:
		return t.String()
	}
	return "unknown"
}

func candidateProtocol(p webrtc.ICEProtocol) string {
	switch p {
	case webrtc.ICEProtocolUDP, webrtc.ICEProtocolTCP:
		return p.String()
	}
	return "unknown"
}

func (s *BridgeSession) recordPair(leg Leg, pair *webrtc.ICECandidatePair) {
	if s.closed.Load() || pair == nil || pair.Local == nil || pair.Remote == nil {
		return
	}
	d := s.diagnostics
	event := icePairEvent{
		Leg: leg.String(), ElapsedMs: time.Since(d.start).Milliseconds(),
		LocalType: candidateType(pair.Local.Typ), LocalProtocol: candidateProtocol(pair.Local.Protocol),
		RemoteType: candidateType(pair.Remote.Typ), RemoteProtocol: candidateProtocol(pair.Remote.Protocol),
	}
	l := d.leg(leg)
	l.pairSelections.Add(1)
	if pair.Remote.Typ == webrtc.ICECandidateTypeRelay {
		l.clientRelaySeen.Store(true)
	}
	l.lastPair.Store(&event)
	d.emit(s.CallID, "ice_pair", event)
}

// Only count packets read from a local WebRTC leg, never peer injections.
// All times are monotonic offsets from the creation of this bridge session.
func (d *mediaDiagnostics) recordRTP(from Leg, timing *rtpTiming, pkt *rtp.Packet) {
	l := d.leg(from)
	at := time.Since(d.start)
	ms := at.Milliseconds()
	if l.received.Add(1) == 1 {
		l.firstMs.Store(ms)
	}
	l.lastMs.Store(ms)
	timing.observe(l, at, pkt.SSRC, pkt.SequenceNumber, pkt.Timestamp)
}

// The gap is between consecutive reads on this relay, not between packets at
// the remote decoder. Signed deltas keep duplicates and late arrivals visible.
// LagAfter1sMs compares elapsed time and media advance from just before the
// gap to the first in-order packet at least one second after it. -1 means no
// comparable observation. It is neither absolute path delay nor NetEq depth.
type rtpGap struct {
	GapMs        int64 `json:"gap_ms"`
	AtMs         int64 `json:"at_ms"`
	RTPAdvanceMs int64 `json:"rtp_advance_ms"`
	SeqAdvance   int16 `json:"seq_advance"`
	InOrder      bool  `json:"in_order"`
	LagAfter1sMs int64 `json:"lag_after_1s_ms"`
	FollowupMs   int64 `json:"followup_ms,omitempty"`
}

// Lag compares elapsed and Opus media time since their lowest difference on
// this stream. A long call may accumulate clock drift: retain the largest
// single increase separately, even when a later packet sets the overall peak.
// Both snapshots compare consecutive forward packets. If a duplicate or late
// packet intervened, InOrder is false. The follow-up uses the same baseline.
type rtpLag struct {
	rtpGap
	BaselineMs  int64 `json:"baseline_ms"`
	LagBeforeMs int64 `json:"lag_before_ms"`
	LagMs       int64 `json:"lag_ms"`
	StepMs      int64 `json:"step_ms"`
}

// Count only gaps of at least six 20 ms frames between consecutive, in-order
// packets. Aligned gaps are compatible with silence suppression. A positive
// step can also come from network delay: it does not prove a capture outage.
// Keep the first and two most recent positions per class, independently of
// the maxima. This bounds both the session state and the 4 KiB summary.
type longRTPGaps struct {
	AlignedCount        uint64      `json:"aligned_count"`
	AlignedFirstAtMs    int64       `json:"aligned_first_at_ms,omitempty"`
	AlignedPreviousAtMs int64       `json:"aligned_previous_at_ms,omitempty"`
	AlignedLastAtMs     int64       `json:"aligned_last_at_ms,omitempty"`
	LagCount            uint64      `json:"lag_count"`
	LagFirstAtMs        int64       `json:"lag_first_at_ms,omitempty"`
	LagPrevious         longLagStep `json:"lag_previous,omitzero"`
	LagLast             longLagStep `json:"lag_last,omitzero"`
	OtherCount          uint64      `json:"other_count"`
}

type longLagStep struct {
	AtMs   int64 `json:"at_ms"`
	GapMs  int64 `json:"gap_ms"`
	StepMs int64 `json:"step_ms"`
}

// Multiple track readers can contribute to one leg. Ordinary traffic never
// takes this lock. Classify before rounding to milliseconds for the export.
func (l *legDiagnostics) recordLongGap(at, gap, delta time.Duration) {
	l.longGapMu.Lock()
	defer l.longGapMu.Unlock()
	g := &l.longGaps
	ms := at.Milliseconds()
	switch {
	case delta >= 100*time.Millisecond:
		g.LagCount++
		if g.LagCount == 1 || ms < g.LagFirstAtMs {
			g.LagFirstAtMs = ms
		}
		event := longLagStep{
			AtMs: ms, GapMs: gap.Round(time.Millisecond).Milliseconds(),
			StepMs: delta.Round(time.Millisecond).Milliseconds(),
		}
		if ms >= g.LagLast.AtMs {
			g.LagPrevious, g.LagLast = g.LagLast, event
		} else if ms > g.LagPrevious.AtMs {
			g.LagPrevious = event
		}
	case delta >= -40*time.Millisecond && delta <= 40*time.Millisecond:
		g.AlignedCount++
		if g.AlignedCount == 1 || ms < g.AlignedFirstAtMs {
			g.AlignedFirstAtMs = ms
		}
		if ms >= g.AlignedLastAtMs {
			g.AlignedPreviousAtMs, g.AlignedLastAtMs = g.AlignedLastAtMs, ms
		} else if ms > g.AlignedPreviousAtMs {
			g.AlignedPreviousAtMs = ms
		}
	default:
		// Partial or excessive clock advance, including a burst catching up.
		g.OtherCount++
	}
}

// Each track reader follows at most two immutable snapshots. A different
// reader or a new peak can replace either while this reader waits for a sample.
type lagWatch struct {
	peak         *rtpLag
	at, baseline time.Duration
}

func (w *lagWatch) observe(target *atomic.Pointer[rtpLag], byStep bool, sample rtpLag, at, transit, baseline time.Duration) {
	for old := target.Load(); ; old = target.Load() {
		if byStep {
			if sample.StepMs <= 0 || (old != nil && sample.StepMs <= old.StepMs) {
				break
			}
		} else if sample.LagMs <= 0 || (old != nil && sample.LagMs <= old.LagMs) {
			break
		}
		next := sample
		if target.CompareAndSwap(old, &next) {
			*w = lagWatch{peak: &next, at: at, baseline: baseline}
			return
		}
	}
	if w.peak != nil && at-w.at >= time.Second {
		updated := *w.peak
		updated.LagAfter1sMs = max(0, (transit - w.baseline).Round(time.Millisecond).Milliseconds())
		updated.FollowupMs = (at - w.at).Milliseconds()
		target.CompareAndSwap(w.peak, &updated)
		w.peak = nil
	}
}

// Only the reader goroutine holds the previous headers. Neither stream
// identifiers nor absolute timestamps/sequence numbers enter the summary.
type rtpMark struct {
	at  time.Duration
	seq uint16
	ts  uint32
}

type rtpTiming struct {
	started          bool
	ssrc             uint32
	previous, newest rtpMark
	transit, minimum time.Duration
	baselineAt       time.Duration
	lag, lagStep     lagWatch
	pending          *rtpGap
	before, after    rtpMark
}

// Opus RTP always uses a 48 kHz clock. Subtract before converting for wrap.
func mediaDelta(ts, prev uint32) time.Duration {
	return time.Duration(int32(ts-prev)) * time.Second / 48000
}

func (t *rtpTiming) observe(l *legDiagnostics, at time.Duration, ssrc uint32, seq uint16, ts uint32) {
	mark := rtpMark{at, seq, ts}
	if !t.started || t.ssrc != ssrc {
		*t = rtpTiming{started: true, ssrc: ssrc, previous: mark, newest: mark, baselineAt: at}
		return
	}
	prev := t.previous
	t.previous = mark
	step := mediaDelta(ts, t.newest.ts)
	forward := int16(seq-t.newest.seq) > 0
	inOrder := forward && step >= 0 && prev == t.newest
	gap := (at - prev.at).Round(time.Millisecond).Milliseconds()
	for old := l.maxGap.Load(); old == nil || gap > old.GapMs; old = l.maxGap.Load() {
		next := &rtpGap{
			GapMs: gap, AtMs: at.Milliseconds(),
			RTPAdvanceMs: mediaDelta(ts, prev.ts).Round(time.Millisecond).Milliseconds(),
			SeqAdvance:   int16(seq - prev.seq), InOrder: inOrder, LagAfter1sMs: -1,
		}
		if l.maxGap.CompareAndSwap(old, next) {
			if inOrder {
				t.pending, t.before, t.after = next, prev, mark
			}
			break
		}
	}
	if !forward { // Do not move the media clock back for duplicates or reordering.
		return
	}
	if step < 0 { // A forward sequence number with a restarted timestamp.
		*t = rtpTiming{started: true, ssrc: ssrc, previous: mark, newest: mark, baselineAt: at}
		return
	}

	// Integrate signed per-packet differences across timestamp wraps. A burst
	// consumes lag, whereas silence suppression normally advances both clocks.
	before := t.transit - t.minimum
	interval := at - t.newest.at
	delta := interval - step
	if interval >= 120*time.Millisecond && inOrder && seq-t.newest.seq == 1 {
		l.recordLongGap(at, interval, delta)
	}
	t.transit += delta
	if t.transit <= t.minimum {
		t.minimum, t.baselineAt = t.transit, at
	}
	sample := rtpLag{
		rtpGap: rtpGap{
			AtMs: at.Milliseconds(), GapMs: interval.Round(time.Millisecond).Milliseconds(),
			RTPAdvanceMs: step.Round(time.Millisecond).Milliseconds(),
			SeqAdvance:   int16(seq - t.newest.seq), InOrder: inOrder, LagAfter1sMs: -1,
		},
		BaselineMs:  t.baselineAt.Milliseconds(),
		LagBeforeMs: before.Round(time.Millisecond).Milliseconds(),
		LagMs:       (t.transit - t.minimum).Round(time.Millisecond).Milliseconds(),
		StepMs:      delta.Round(time.Millisecond).Milliseconds(),
	}
	t.lag.observe(&l.maxLag, false, sample, at, t.transit, t.minimum)
	t.lagStep.observe(&l.maxLagStep, true, sample, at, t.transit, t.minimum)
	t.newest = mark
	if t.pending != nil && at-t.after.at >= time.Second {
		updated := *t.pending
		residual := at - t.before.at - mediaDelta(ts, t.before.ts)
		updated.LagAfter1sMs = max(0, residual.Round(time.Millisecond).Milliseconds())
		updated.FollowupMs = (at - t.after.at).Milliseconds()
		l.maxGap.CompareAndSwap(t.pending, &updated)
		t.pending = nil
	}
}

// A successful WriteRTP does not imply delivery. In particular, the unused
// local track of a cross-node call can accept writes with no Pion bindings.
// Keep such pre-selection calls separate from attempts after ICE selection.
func (s *BridgeSession) writeRTP(to Leg, dst *webrtc.TrackLocalStaticRTP, pkt *rtp.Packet) error {
	if s.diagnostics == nil {
		return dst.WriteRTP(pkt)
	}
	l := s.diagnostics.leg(to)
	if l.lastPair.Load() == nil {
		l.writesBeforePair.Add(1)
		return dst.WriteRTP(pkt)
	}
	l.writeAttempts.Add(1)
	err := dst.WriteRTP(pkt)
	if err != nil {
		l.writeErrors.Add(1)
	}
	return err
}

type mediaSummary struct {
	DurationMs int64      `json:"duration_ms"`
	Android    legSummary `json:"android"`
	IOS        legSummary `json:"ios"`
}

type legSummary struct {
	LastPair         icePairEvent `json:"last_pair,omitzero"`
	PairSelections   uint64       `json:"pair_selections"`
	ClientRelaySeen  bool         `json:"client_relay_seen"`
	ICEAddErrors     uint64       `json:"ice_add_errors"`
	RTPReceived      uint64       `json:"rtp_received"`
	FirstRTPMs       int64        `json:"first_rtp_ms"`
	LastRTPMs        int64        `json:"last_rtp_ms"`
	MaxRTPGap        rtpGap       `json:"max_rtp_gap,omitzero"`
	MaxRTPLagMs      int64        `json:"max_rtp_lag_ms"`
	MaxRTPLag        rtpLag       `json:"max_rtp_lag,omitzero"`
	MaxRTPLagStep    rtpLag       `json:"max_rtp_lag_step,omitzero"`
	LongRTPGaps      longRTPGaps  `json:"long_rtp_gaps,omitzero"`
	ReadErrors       uint64       `json:"read_errors"`
	WriteAttempts    uint64       `json:"write_attempts"`
	WritesBeforePair uint64       `json:"writes_before_pair"`
	WriteErrors      uint64       `json:"write_errors"`
}

func (l *legDiagnostics) summary() legSummary {
	s := legSummary{
		PairSelections: l.pairSelections.Load(), ClientRelaySeen: l.clientRelaySeen.Load(),
		ICEAddErrors: l.iceAddErrors.Load(), RTPReceived: l.received.Load(),
		FirstRTPMs: -1, LastRTPMs: -1, ReadErrors: l.readErrors.Load(),
		WriteAttempts: l.writeAttempts.Load(), WritesBeforePair: l.writesBeforePair.Load(),
		WriteErrors: l.writeErrors.Load(),
	}
	if peak := l.maxLag.Load(); peak != nil {
		s.MaxRTPLagMs, s.MaxRTPLag = peak.LagMs, *peak
	}
	if step := l.maxLagStep.Load(); step != nil {
		s.MaxRTPLagStep = *step
	}
	if gap := l.maxGap.Load(); gap != nil {
		s.MaxRTPGap = *gap
	}
	l.longGapMu.Lock()
	s.LongRTPGaps = l.longGaps
	l.longGapMu.Unlock()
	if pair := l.lastPair.Load(); pair != nil {
		s.LastPair = *pair
	}
	if s.RTPReceived != 0 {
		s.FirstRTPMs, s.LastRTPMs = l.firstMs.Load(), l.lastMs.Load()
	}
	return s
}

func (d *mediaDiagnostics) summary() mediaSummary {
	return mediaSummary{
		DurationMs: time.Since(d.start).Milliseconds(),
		Android:    d.android.summary(), IOS: d.ios.summary(),
	}
}
