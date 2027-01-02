package media

import (
	"encoding/json"
	"math"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/pion/rtp"
	"github.com/pion/webrtc/v4"
)

func TestMediaDiagnosticsRedactionAndPlaceholder(t *testing.T) {
	const callID = "sensitive-user-input"
	var pairs []icePairEvent
	var summaries []mediaSummary
	mgr, err := NewBridgeManager(BridgeManagerConfig{
		Diagnostics: func(id, event string, data any) {
			if id != callID {
				t.Fatalf("incorrect correlation key")
			}
			b, err := json.Marshal(data)
			if err != nil || len(b) > 4096 || strings.Contains(string(b), callID) ||
				strings.Contains(string(b), "192.0.2.") || strings.Contains(string(b), "62123") {
				t.Fatalf("invalid or sensitive diagnostics: %s (%v)", b, err)
			}
			switch event {
			case "ice_pair":
				pairs = append(pairs, data.(icePairEvent))
			case "media_summary":
				summaries = append(summaries, data.(mediaSummary))
			default:
				t.Fatalf("unexpected event %q", event)
			}
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer mgr.CloseAll()
	s, err := mgr.GetOrCreateSession(callID)
	if err != nil {
		t.Fatal(err)
	}

	pair := &webrtc.ICECandidatePair{
		Local: &webrtc.ICECandidate{
			Typ: webrtc.ICECandidateTypeHost, Protocol: webrtc.ICEProtocolUDP,
			Foundation: callID, Address: "192.0.2.3", Port: 62123,
		},
		Remote: &webrtc.ICECandidate{
			Typ: webrtc.ICECandidateTypeRelay, Protocol: webrtc.ICEProtocolUDP,
			RelatedAddress: "192.0.2.4", SDPMid: callID,
		},
	}
	s.recordPair(LegIOS, nil)
	s.recordPair(LegIOS, &webrtc.ICECandidatePair{})
	s.recordPair(LegIOS, pair)
	pair.Local.Typ, pair.Remote.Typ = webrtc.ICECandidateTypeHost, webrtc.ICECandidateTypePrflx
	pair.Local.Protocol, pair.Remote.Protocol = webrtc.ICEProtocolTCP, webrtc.ICEProtocolTCP
	s.recordPair(LegIOS, pair)

	pkt := &rtp.Packet{Header: rtp.Header{Version: 2, PayloadType: 111}, Payload: []byte(callID)}
	raw, err := pkt.Marshal()
	if err != nil {
		t.Fatal(err)
	}
	if err := s.InjectRemotePeerRTP(LegIOS, raw); err != nil {
		t.Fatal(err)
	}
	if err := s.writeRTP(LegAndroid, s.iosToAndroid, pkt); err != nil {
		t.Fatal(err)
	}
	s.Close()
	s.Close()
	s.recordPair(LegAndroid, pair)
	if len(pairs) != 2 || pairs[0].RemoteType != "relay" || pairs[0].RemoteProtocol != "udp" ||
		pairs[1].RemoteType != "prflx" || pairs[1].RemoteProtocol != "tcp" {
		t.Fatalf("unexpected ICE observations: %+v", pairs)
	}
	if len(summaries) != 1 {
		t.Fatalf("got %d summaries", len(summaries))
	}
	ios, android := summaries[0].IOS, summaries[0].Android
	if !ios.ClientRelaySeen || ios.PairSelections != 2 || ios.LastPair != pairs[1] ||
		ios.WriteAttempts != 1 || ios.RTPReceived != 0 || ios.FirstRTPMs != -1 || ios.LastRTPMs != -1 {
		t.Fatalf("bad iOS summary: %+v", ios)
	}
	if android.PairSelections != 0 || android.ClientRelaySeen || android.WriteAttempts != 0 ||
		android.WritesBeforePair != 1 || android.WriteErrors != 0 {
		t.Fatalf("unpaired write marked as a client delivery: %+v", android)
	}
}

func TestMediaDiagnosticsSelectedTURN(t *testing.T) {
	turn, err := StartEmbeddedTURN(TURNConfig{
		ListenAddr: "127.0.0.1:0", PublicIP: "127.0.0.1", HMACSecret: "test-only",
	})
	if err != nil {
		t.Fatal(err)
	}
	defer turn.Close()
	selected := make(chan icePairEvent, 1)
	mgr, err := NewBridgeManager(BridgeManagerConfig{
		UDPListenAddr: "127.0.0.1:0",
		Diagnostics: func(_ string, event string, data any) {
			if event == "ice_pair" {
				select {
				case selected <- data.(icePairEvent):
				default:
				}
			}
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer mgr.CloseAll()
	session, err := mgr.GetOrCreateSession("turn-only")
	if err != nil {
		t.Fatal(err)
	}
	credentials := turn.IssueCredentials("private-device")
	client, err := webrtc.NewPeerConnection(webrtc.Configuration{
		ICETransportPolicy: webrtc.ICETransportPolicyRelay,
		ICEServers: []webrtc.ICEServer{{
			URLs: credentials.Urls[1:], Username: credentials.Username, Credential: credentials.Credential,
		}},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	if _, err = client.AddTransceiverFromKind(webrtc.RTPCodecTypeAudio); err != nil {
		t.Fatal(err)
	}
	offer, err := client.CreateOffer(nil)
	if err != nil {
		t.Fatal(err)
	}
	gathered := webrtc.GatheringCompletePromise(client)
	if err = client.SetLocalDescription(offer); err != nil {
		t.Fatal(err)
	}
	select {
	case <-gathered:
	case <-time.After(5 * time.Second):
		t.Fatal("local TURN candidate gathering timed out")
	}
	answer, err := session.AcceptRemoteOffer(LegAndroid, client.LocalDescription().SDP)
	if err != nil {
		t.Fatal(err)
	}
	if err = client.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: answer}); err != nil {
		t.Fatal(err)
	}
	select {
	case event := <-selected:
		if event.Leg != "android" || event.RemoteType != "relay" || event.RemoteProtocol != "udp" {
			t.Fatalf("expected selected TURN path, got %+v", event)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("no selected client TURN pair")
	}
}

func TestRTPGapRecoveryAndClockAdvance(t *testing.T) {
	for _, tc := range []struct {
		name                           string
		advance, burst, peak, residual int
	}{
		{"stalled_clock", 20, 0, 280, 280},
		{"late_burst", 20, 14, 280, 0},
		{"silence_timestamp_jump", 300, 0, 0, 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var l legDiagnostics
			var timing rtpTiming
			var seq uint16 = 65535
			var ts uint32 = 0xfffffe00
			step := func(ms, media int) {
				seq++
				ts += uint32(media * 48)
				timing.observe(&l, time.Duration(ms)*time.Millisecond, 987654321, seq, ts)
			}
			timing.observe(&l, 35*time.Millisecond, 987654321, seq, ts)
			step(335, tc.advance) // both sequence and timestamp wrap
			initial := l.summary()
			for range tc.burst {
				step(335, 20)
			}
			for ms := 355; ms <= 1335; ms += 20 {
				step(ms, 20)
			}
			s := l.summary()
			g := s.MaxRTPGap
			if initial.MaxRTPGap.LagAfter1sMs != -1 || g.AtMs != 335 || g.GapMs != 300 ||
				g.SeqAdvance != 1 || !g.InOrder || g.RTPAdvanceMs != int64(tc.advance) ||
				g.FollowupMs != 1000 || g.LagAfter1sMs != int64(tc.residual) || s.MaxRTPLagMs != int64(tc.peak) {
				t.Fatalf("unexpected timing: %+v", s)
			}
			if tc.peak > 0 {
				for _, lag := range []rtpLag{s.MaxRTPLag, s.MaxRTPLagStep} {
					if lag.rtpGap != g || lag.BaselineMs != 35 || lag.LagBeforeMs != 0 ||
						lag.LagMs != int64(tc.peak) || lag.StepMs != int64(tc.peak) {
						t.Fatalf("unexpected lag: %+v", lag)
					}
				}
			} else if s.MaxRTPLag != (rtpLag{}) || s.MaxRTPLagStep != (rtpLag{}) {
				t.Fatalf("clock-aligned silence reported lag: %+v", s)
			}
			data, err := json.Marshal(s)
			if err != nil || strings.Contains(string(data), "987654321") || strings.Contains(string(data), "65535") ||
				strings.Contains(string(data), "4294966784") {
				t.Fatalf("raw header values leaked: %s", data)
			}
		})
	}
}

func TestRTPLagSeparatesClockJumpFromLongerGapAndDrift(t *testing.T) {
	var l legDiagnostics
	var timing rtpTiming
	var seq uint16
	var ts uint32
	arrive := func(ms, advance int) {
		seq++
		ts += uint32(advance * 48)
		timing.observe(&l, time.Duration(ms)*time.Millisecond, 1, seq, ts)
	}
	arrive(20, 0)
	arrive(425, 400) // longest silence gap, but only 5 ms extra transit
	arrive(440, 20)
	arrive(810, 20) // largest relative increase
	for i := 1; i <= 50; i++ {
		arrive(810+i*20, 20)
	}
	s := l.summary()
	if s.MaxRTPGap.AtMs != 425 || s.MaxRTPGap.GapMs != 405 || s.MaxRTPLagMs != 350 ||
		s.MaxRTPLag.AtMs != 810 || s.MaxRTPLag.GapMs != 370 || s.MaxRTPLag.RTPAdvanceMs != 20 ||
		s.MaxRTPLag.BaselineMs != 440 || s.MaxRTPLag.LagAfter1sMs != 350 ||
		s.MaxRTPLag.FollowupMs != 1000 || s.MaxRTPLagStep != s.MaxRTPLag {
		t.Fatalf("gap and lag were conflated: %+v", s)
	}
	// A later, gradual rise can displace the maximum, but not the isolated step.
	for i := 1; i <= 80; i++ {
		arrive(1810+i*21, 20)
	}
	for i := 1; i <= 50; i++ {
		arrive(3490+i*20, 20)
	}
	p := l.summary()
	if p.MaxRTPLagStep != s.MaxRTPLagStep || p.MaxRTPLagMs != 430 ||
		p.MaxRTPLag.AtMs != 3490 || p.MaxRTPLag.BaselineMs != 440 ||
		p.MaxRTPLag.LagBeforeMs != 429 || p.MaxRTPLag.StepMs != 1 ||
		p.MaxRTPLag.LagAfter1sMs != 430 || p.MaxRTPLag.FollowupMs != 1000 {
		t.Fatalf("lost lag context: %+v", p)
	}
}

func TestRTPLagFollowUpDoesNotCrossStreams(t *testing.T) {
	for _, newSSRC := range []uint32{1, 2} {
		var l legDiagnostics
		var timing rtpTiming
		timing.observe(&l, 0, 1, 1, 960)
		timing.observe(&l, 20*time.Millisecond, 1, 2, 1920)
		timing.observe(&l, 100*time.Millisecond, 1, 1, 960)  // late packet
		timing.observe(&l, 180*time.Millisecond, 1, 2, 1920) // duplicate
		timing.observe(&l, 200*time.Millisecond, 1, 3, 2880)
		// A timestamp restart or SSRC change cancels both pending observations.
		timing.observe(&l, 210*time.Millisecond, newSSRC, 4, 0)
		timing.observe(&l, 1210*time.Millisecond, newSSRC, 5, 48000)
		s := l.summary()
		peak := s.MaxRTPLag
		if peak != s.MaxRTPLagStep || peak.InOrder || peak.AtMs != 200 ||
			peak.GapMs != 180 || peak.RTPAdvanceMs != 20 || peak.SeqAdvance != 1 ||
			peak.LagMs != 160 || peak.LagAfter1sMs != -1 || peak.FollowupMs != 0 {
			t.Fatalf("invalid cross-stream/late packet comparison: %+v", s)
		}
	}
}

func TestRTPLagFollowUpHoldsOriginalBaseline(t *testing.T) {
	var l legDiagnostics
	var timing rtpTiming
	timing.observe(&l, 0, 1, 1, 0)
	timing.observe(&l, 320*time.Millisecond, 1, 2, 960)
	// Catch up 400 ms, then add 80 ms of delay against a new minimum.
	timing.observe(&l, 340*time.Millisecond, 1, 23, 22080)
	timing.observe(&l, 1320*time.Millisecond, 1, 68, 65280)
	s := l.summary()
	if s.MaxRTPLagMs != 300 || s.MaxRTPLag.LagAfter1sMs != 0 ||
		s.MaxRTPLagStep.LagAfter1sMs != 0 || s.MaxRTPLag.FollowupMs != 1000 {
		t.Fatalf("baseline shifted during observation: %+v", s)
	}
}

func TestRTPLongGapsByClockAdvance(t *testing.T) {
	var l legDiagnostics
	var timing rtpTiming
	var ts uint32 = 0xfffffe00
	var seq uint16 = 65535
	var at time.Duration
	timing.observe(&l, at, 1, seq, ts)
	arrive := func(gap, media int) {
		at += time.Duration(gap) * time.Millisecond
		ts += uint32(media * 48)
		seq++
		timing.observe(&l, at, 1, seq, ts)
	}
	arrive(404, 400) // DTX-like, wraps both clocks
	arrive(20, 20)
	arrive(326, 20) // smaller wall gap, much larger step
	arrive(21, 0)   // another peak, too short to count
	s := l.summary()
	g := s.LongRTPGaps
	if s.MaxRTPGap.GapMs != 404 || s.MaxRTPLagStep.StepMs != 306 || s.MaxRTPLag.AtMs != 771 ||
		g.AlignedCount != 1 || g.AlignedFirstAtMs != 404 || g.AlignedLastAtMs != 404 ||
		g.LagCount != 1 || g.LagFirstAtMs != 750 || g.LagLast != (longLagStep{AtMs: 750, GapMs: 326, StepMs: 306}) {
		t.Fatalf("lost shorter gap or conflated clock advance: %+v", s)
	}
	arrive(120, 20)  // exact lower bounds
	arrive(200, 120) // ambiguous advance
	arrive(200, 260) // media advances faster than arrivals
	arrive(200, 240) // aligned, negative edge
	arrive(200, 160) // aligned, positive edge
	arrive(140, 0)   // new sequence, stalled timestamp
	g = l.summary().LongRTPGaps
	if g.AlignedCount != 3 || g.AlignedFirstAtMs != 404 || g.AlignedPreviousAtMs != 1491 ||
		g.AlignedLastAtMs != 1691 || g.LagCount != 3 || g.LagFirstAtMs != 750 ||
		g.LagPrevious != (longLagStep{AtMs: 891, GapMs: 120, StepMs: 100}) ||
		g.LagLast != (longLagStep{AtMs: 1831, GapMs: 140, StepMs: 140}) || g.OtherCount != 2 {
		t.Fatalf("unexpected long gap timeline: %+v", g)
	}
}

func TestRTPLongGapsExcludeDiscontinuities(t *testing.T) {
	var l legDiagnostics
	var timing rtpTiming
	const ms = time.Millisecond
	timing.observe(&l, 0, 1, 1, 0)
	timing.observe(&l, 120*ms-1, 1, 2, 960) // would round to 120 ms
	timing.observe(&l, 500*ms, 1, 4, 1920)  // missing packet
	timing.observe(&l, 800*ms, 1, 4, 1920)  // duplicate
	timing.observe(&l, 1100*ms, 1, 3, 1440) // reordering
	timing.observe(&l, 1400*ms, 1, 5, 2880) // previous read was late
	timing.observe(&l, 1700*ms, 1, 6, 0)    // clock restart
	timing.observe(&l, 2000*ms, 2, 7, 960)  // new stream
	s := l.summary()
	if s.LongRTPGaps != (longRTPGaps{}) {
		t.Fatalf("misclassified discontinuity: %+v", s.LongRTPGaps)
	}
	b, err := json.Marshal(s)
	if err != nil || strings.Contains(string(b), "long_rtp_gaps") {
		t.Fatalf("non-empty gap data: %s (%v)", b, err)
	}
}

func TestRTPLongGapsConcurrentReaders(t *testing.T) {
	var l legDiagnostics
	var wg sync.WaitGroup
	for i := range 4 {
		wg.Go(func() {
			var timing rtpTiming
			base := time.Duration(i) * time.Second
			timing.observe(&l, base, 1, 1, 0)
			timing.observe(&l, base+200*time.Millisecond, 1, 2, 9600)
			timing.observe(&l, base+500*time.Millisecond, 1, 3, 10560)
			_ = l.summary()
		})
	}
	wg.Wait()
	g := l.summary().LongRTPGaps
	if g.AlignedCount != 4 || g.AlignedFirstAtMs != 200 || g.AlignedPreviousAtMs != 2200 || g.AlignedLastAtMs != 3200 ||
		g.LagCount != 4 || g.LagFirstAtMs != 500 || g.LagPrevious.AtMs != 2500 || g.LagLast.AtMs != 3500 {
		t.Fatalf("interleaved reader timeline: %+v", g)
	}
}

func TestRTPDiagnosticSummaryBudget(t *testing.T) {
	// Exercise the wider-than-realistic limits of every counter on both legs.
	const m, n = math.MaxInt64, math.MaxUint64
	gap := rtpGap{GapMs: m, AtMs: m, RTPAdvanceMs: -m, SeqAdvance: math.MinInt16, LagAfter1sMs: m, FollowupMs: m}
	peak := rtpLag{rtpGap: gap, BaselineMs: m, LagBeforeMs: m, LagMs: m, StepMs: m}
	step := longLagStep{AtMs: m, GapMs: m, StepMs: m}
	leg := legSummary{
		LastPair: icePairEvent{Leg: "android", ElapsedMs: m, LocalType: "unknown", RemoteType: "unknown",
			LocalProtocol: "unknown", RemoteProtocol: "unknown"},
		PairSelections: n, ICEAddErrors: n, RTPReceived: n, FirstRTPMs: m, LastRTPMs: m,
		MaxRTPGap: gap, MaxRTPLagMs: m, MaxRTPLag: peak, MaxRTPLagStep: peak,
		LongRTPGaps: longRTPGaps{
			AlignedCount: n, AlignedFirstAtMs: m, AlignedPreviousAtMs: m, AlignedLastAtMs: m,
			LagCount: n, LagFirstAtMs: m, LagPrevious: step, LagLast: step, OtherCount: n,
		},
		ReadErrors: n, WriteAttempts: n, WritesBeforePair: n, WriteErrors: n,
	}
	data, err := json.Marshal(mediaSummary{DurationMs: m, Android: leg, IOS: leg})
	if err != nil || len(data) > 4096 || strings.Count(string(data), `"max_rtp_lag_step"`) != 2 ||
		strings.Count(string(data), `"long_rtp_gaps"`) != 2 {
		t.Fatalf("invalid summary (%d bytes): %v", len(data), err)
	}
	t.Logf("maximum media summary size: %d bytes", len(data))
}

func BenchmarkRTPTiming(b *testing.B) {
	var l legDiagnostics
	var timing rtpTiming
	b.ReportAllocs()
	for i := 0; i < b.N; i++ {
		// 50 packets per second with 0-10 ms arrival jitter.
		at := time.Duration(20*i+i%11) * time.Millisecond
		timing.observe(&l, at, 1, uint16(i), uint32(960*i))
	}
}

func TestRTPGapReorderAndSourceSwitch(t *testing.T) {
	var l legDiagnostics
	var timing rtpTiming
	timing.observe(&l, 0, 99, 20, 9600)
	timing.observe(&l, 40*time.Millisecond, 99, 22, 11520)
	timing.observe(&l, 42*time.Millisecond, 99, 21, 10560)
	timing.observe(&l, 44*time.Millisecond, 99, 22, 11520)
	timing.observe(&l, 60*time.Millisecond, 99, 23, 12480)
	timing.observe(&l, 2*time.Second, 100, 100, 123)
	timing.observe(&l, 2020*time.Millisecond, 100, 101, 1083)
	s := l.summary()
	if s.MaxRTPLagMs != 0 || s.MaxRTPGap.GapMs != 40 || s.MaxRTPGap.RTPAdvanceMs != 40 ||
		s.MaxRTPGap.SeqAdvance != 2 || s.MaxRTPGap.LagAfter1sMs != -1 {
		t.Fatalf("source switch or reordered packet distorted timing: %+v", s)
	}
	timing.observe(&l, 2100*time.Millisecond, 100, 100, 123)
	s = l.summary()
	if g := s.MaxRTPGap; g.GapMs != 80 || g.InOrder || g.SeqAdvance != -1 ||
		g.RTPAdvanceMs != -20 || s.MaxRTPLagMs != 0 {
		t.Fatalf("gap ending in a late packet: %+v", s)
	}
}
