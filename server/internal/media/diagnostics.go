package media

import (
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
func (d *mediaDiagnostics) recordRTP(from Leg) {
	l := d.leg(from)
	ms := time.Since(d.start).Milliseconds()
	if l.received.Add(1) == 1 {
		l.firstMs.Store(ms)
	}
	l.lastMs.Store(ms)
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
