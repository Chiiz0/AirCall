package media

import (
	"io"
	"net"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
	"github.com/pion/rtp"
	"github.com/pion/webrtc/v4"
)

func TestEmbeddedTURNAndZeroTranscodeOpusBridge(t *testing.T) {
	turnSrv, err := StartEmbeddedTURN(TURNConfig{
		ListenAddr: "127.0.0.1:0",
		PublicIP:   "127.0.0.1",
		HMACSecret: "unit-test-turn-secret",
		MinPort:    51000,
		MaxPort:    51050,
		CredTTL:    1 * time.Hour,
	})
	if err != nil {
		t.Fatalf("StartEmbeddedTURN: %v", err)
	}
	defer turnSrv.Close()

	creds := turnSrv.IssueCredentials("iphone-16")
	if !turnSrv.ValidateCredentials(creds.Username, creds.Credential) {
		t.Fatalf("expected issued TURN HMAC credentials to validate")
	}
	if turnSrv.ValidateCredentials(creds.Username, "wrong-password") {
		t.Fatalf("expected tampered TURN credential to be rejected")
	}

	// Spin up simulated Android and iOS Pion PeerConnections connected through BridgeManager (with single-port ICEUDPMux).
	var (
		iceMu           sync.Mutex
		androidClientPC *webrtc.PeerConnection
		iosClientPC     *webrtc.PeerConnection
		pendingAndICE   []webrtc.ICECandidateInit
		pendingIOSICE   []webrtc.ICECandidateInit
	)

	addOrQueueClientICE := func(leg Leg, init webrtc.ICECandidateInit) {
		iceMu.Lock()
		defer iceMu.Unlock()
		if leg == LegAndroid {
			if androidClientPC == nil || androidClientPC.RemoteDescription() == nil ||
				androidClientPC.SignalingState() == webrtc.SignalingStateHaveLocalOffer {
				pendingAndICE = append(pendingAndICE, init)
				return
			}
			_ = androidClientPC.AddICECandidate(init)
		} else {
			if iosClientPC == nil || iosClientPC.RemoteDescription() == nil ||
				iosClientPC.SignalingState() == webrtc.SignalingStateHaveLocalOffer {
				pendingIOSICE = append(pendingIOSICE, init)
				return
			}
			_ = iosClientPC.AddICECandidate(init)
		}
	}

	flushClientICE := func(leg Leg) {
		iceMu.Lock()
		defer iceMu.Unlock()
		if leg == LegAndroid && androidClientPC != nil {
			for _, c := range pendingAndICE {
				_ = androidClientPC.AddICECandidate(c)
			}
			pendingAndICE = nil
		} else if leg == LegIOS && iosClientPC != nil {
			for _, c := range pendingIOSICE {
				_ = iosClientPC.AddICECandidate(c)
			}
			pendingIOSICE = nil
		}
	}

	summaries := make(chan mediaSummary, 1)
	mgr, err := NewBridgeManager(BridgeManagerConfig{
		UDPListenAddr: "127.0.0.1:0",
		Diagnostics: func(_ string, event string, data any) {
			if event == "media_summary" {
				summaries <- data.(mediaSummary)
			}
		},
		OnLocalICE: func(callID string, leg Leg, ice *bridgev1.RtcIce) {
			mline := uint16(ice.SdpMlineIndex)
			init := webrtc.ICECandidateInit{
				Candidate:     ice.Candidate,
				SDPMLineIndex: &mline,
			}
			if ice.SdpMid != "" {
				mid := ice.SdpMid
				init.SDPMid = &mid
			}
			addOrQueueClientICE(leg, init)
		},
	})
	if err != nil {
		t.Fatalf("NewBridgeManager: %v", err)
	}
	defer mgr.CloseAll()
	if mgr.BoundUDPPort() <= 0 {
		t.Fatalf("expected non-zero single-port ICEUDPMux port, got %d", mgr.BoundUDPPort())
	}

	sess, err := mgr.GetOrCreateSession("call-webrtc-001")
	if err != nil {
		t.Fatalf("GetOrCreateSession: %v", err)
	}
	if got := sess.MediaProtocol(LegIOS); got != "unknown" {
		t.Fatalf("protocol before ICE selection = %q", got)
	}

	// Client PeerConnections use their own ephemeral UDP sockets (not sharing server's ICEUDPMux).
	clientMedia := &webrtc.MediaEngine{}
	if err := clientMedia.RegisterCodec(webrtc.RTPCodecParameters{
		RTPCodecCapability: webrtc.RTPCodecCapability{
			MimeType:    webrtc.MimeTypeOpus,
			ClockRate:   48000,
			Channels:    2,
			SDPFmtpLine: OpusFmtp,
		},
		PayloadType: 111,
	}, webrtc.RTPCodecTypeAudio); err != nil {
		t.Fatal(err)
	}
	clientSE := webrtc.SettingEngine{}
	clientSE.SetIncludeLoopbackCandidate(true)
	clientAPI := webrtc.NewAPI(webrtc.WithMediaEngine(clientMedia), webrtc.WithSettingEngine(clientSE))

	iceMu.Lock()
	androidClientPC, err = clientAPI.NewPeerConnection(webrtc.Configuration{})
	iceMu.Unlock()
	if err != nil {
		t.Fatalf("new androidClientPC: %v", err)
	}
	defer androidClientPC.Close()

	iceMu.Lock()
	iosClientPC, err = clientAPI.NewPeerConnection(webrtc.Configuration{})
	iceMu.Unlock()
	if err != nil {
		t.Fatalf("new iosClientPC: %v", err)
	}
	defer iosClientPC.Close()

	opusCap := webrtc.RTPCodecCapability{
		MimeType:    webrtc.MimeTypeOpus,
		ClockRate:   48000,
		Channels:    2,
		SDPFmtpLine: OpusFmtp,
	}

	androidMicTrack, err := webrtc.NewTrackLocalStaticRTP(opusCap, "phb110-dl", "phb110")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := androidClientPC.AddTrack(androidMicTrack); err != nil {
		t.Fatal(err)
	}

	iosMicTrack, err := webrtc.NewTrackLocalStaticRTP(opusCap, "ios-mic", "ios")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := iosClientPC.AddTrack(iosMicTrack); err != nil {
		t.Fatal(err)
	}

	var iosReceived atomic.Uint64
	var androidReceived atomic.Uint64

	iosClientPC.OnTrack(func(remote *webrtc.TrackRemote, _ *webrtc.RTPReceiver) {
		for {
			if _, _, err := remote.ReadRTP(); err != nil {
				return
			}
			iosReceived.Add(1)
		}
	})
	androidClientPC.OnTrack(func(remote *webrtc.TrackRemote, _ *webrtc.RTPReceiver) {
		for {
			if _, _, err := remote.ReadRTP(); err != nil {
				return
			}
			androidReceived.Add(1)
		}
	})

	androidClientPC.OnICECandidate(func(c *webrtc.ICECandidate) {
		if c == nil {
			return
		}
		j := c.ToJSON()
		_ = sess.AddRemoteICECandidate(LegAndroid, &bridgev1.RtcIce{
			CallId:    "call-webrtc-001",
			Candidate: j.Candidate,
		})
	})
	iosClientPC.OnICECandidate(func(c *webrtc.ICECandidate) {
		if c == nil {
			return
		}
		j := c.ToJSON()
		_ = sess.AddRemoteICECandidate(LegIOS, &bridgev1.RtcIce{
			CallId:    "call-webrtc-001",
			Candidate: j.Candidate,
		})
	})

	// 1. Negotiate Android Leg (Client Offer -> Server Answer)
	andOffer, err := androidClientPC.CreateOffer(nil)
	if err != nil {
		t.Fatal(err)
	}
	if err := androidClientPC.SetLocalDescription(andOffer); err != nil {
		t.Fatal(err)
	}
	andAnswerSDP, err := sess.AcceptRemoteOffer(LegAndroid, andOffer.SDP)
	if err != nil {
		t.Fatalf("AcceptRemoteOffer(Android): %v", err)
	}
	if !strings.Contains(andAnswerSDP, "a=candidate:") {
		t.Fatalf("expected server SDP answer to embed gathered ICE host candidates, got:\n%s", andAnswerSDP)
	}
	if err := androidClientPC.SetRemoteDescription(webrtc.SessionDescription{
		Type: webrtc.SDPTypeAnswer,
		SDP:  andAnswerSDP,
	}); err != nil {
		t.Fatal(err)
	}
	flushClientICE(LegAndroid)

	// 2. Negotiate iOS Leg (Server Pre-Negotiated Offer -> Client Answer)
	srvIOSOfferSDP, err := sess.CreateServerOffer(LegIOS, false)
	if err != nil {
		t.Fatalf("CreateServerOffer(iOS): %v", err)
	}
	if !strings.Contains(srvIOSOfferSDP, "a=candidate:") {
		t.Fatalf("expected server pre-negotiated SDP offer to embed gathered ICE host candidates")
	}
	if err := iosClientPC.SetRemoteDescription(webrtc.SessionDescription{
		Type: webrtc.SDPTypeOffer,
		SDP:  srvIOSOfferSDP,
	}); err != nil {
		t.Fatal(err)
	}
	flushClientICE(LegIOS)
	iosAnswer, err := iosClientPC.CreateAnswer(nil)
	if err != nil {
		t.Fatal(err)
	}
	if err := iosClientPC.SetLocalDescription(iosAnswer); err != nil {
		t.Fatal(err)
	}
	if err := sess.AcceptRemoteAnswer(LegIOS, iosAnswer.SDP); err != nil {
		t.Fatalf("AcceptRemoteAnswer(iOS): %v", err)
	}

	// Pump bidirectional 20ms Opus RTP packets until both sides receive frames!
	deadline := time.Now().Add(8 * time.Second)
	seq := uint16(1)
	ts := uint32(960)
	for time.Now().Before(deadline) {
		pkt := &rtp.Packet{
			Header: rtp.Header{
				Version:        2,
				PayloadType:    111,
				SequenceNumber: seq,
				Timestamp:      ts,
				SSRC:           0x11223344,
			},
			Payload: []byte{0xf8, 0xff, 0xfe, 0x01, 0x02, 0x03}, // Valid synthetic Opus frame bytes
		}
		_ = androidMicTrack.WriteRTP(pkt)
		pkt2 := *pkt
		pkt2.SSRC = 0x55667788
		_ = iosMicTrack.WriteRTP(&pkt2)
		seq++
		ts += 960

		if iosReceived.Load() >= 5 && androidReceived.Load() >= 5 {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}

	if iosReceived.Load() < 5 || androidReceived.Load() < 5 {
		t.Fatalf("bidirectional zero-copy RTP relay stalled: iosReceived=%d androidReceived=%d",
			iosReceived.Load(), androidReceived.Load())
	}

	for _, leg := range []Leg{LegAndroid, LegIOS} {
		if got := sess.MediaProtocol(leg); got != "udp" {
			t.Fatalf("%s selected protocol = %q, want udp", leg, got)
		}
	}

	// 3. Verify Phase 3 ICE Restart re-offer on iOS leg (Wi-Fi -> 5G seamless handoff)
	restartOffer, err := iosClientPC.CreateOffer(&webrtc.OfferOptions{ICERestart: true})
	if err != nil {
		t.Fatalf("CreateOffer(ICERestart): %v", err)
	}
	if err := iosClientPC.SetLocalDescription(restartOffer); err != nil {
		t.Fatal(err)
	}
	restartAnsSDP, err := sess.AcceptRemoteOffer(LegIOS, restartOffer.SDP)
	if err != nil {
		t.Fatalf("AcceptRemoteOffer(ICERestart): %v", err)
	}
	if err := iosClientPC.SetRemoteDescription(webrtc.SessionDescription{
		Type: webrtc.SDPTypeAnswer,
		SDP:  restartAnsSDP,
	}); err != nil {
		t.Fatalf("SetRemoteDescription(ICERestart Answer): %v", err)
	}
	flushClientICE(LegIOS)

	// 4. Verify ActiveMediaStats() and server-driven CreateServerOffer(LegIOS, true) consecutive rollback glare resilience
	stats := mgr.ActiveMediaStats()
	if stats["media_sessions"] != 1 {
		t.Fatalf("expected media_sessions=1, got %v", stats["media_sessions"])
	}
	srvOffer1, err := sess.CreateServerOffer(LegIOS, true)
	if err != nil || !strings.Contains(srvOffer1, "a=ice-ufrag:") {
		t.Fatalf("CreateServerOffer #1 failed: err=%v", err)
	}
	// Back-to-back server ICE restart while still in HaveLocalOffer state must cleanly rollback and succeed!
	srvOffer2, err := sess.CreateServerOffer(LegIOS, true)
	if err != nil || !strings.Contains(srvOffer2, "a=ice-ufrag:") {
		t.Fatalf("CreateServerOffer #2 rollback glare handling failed: err=%v", err)
	}
	mgr.CloseSession(sess.CallID)
	select {
	case summary := <-summaries:
		for _, leg := range []legSummary{summary.Android, summary.IOS} {
			if leg.PairSelections == 0 || leg.LastPair.LocalProtocol != "udp" || leg.ClientRelaySeen ||
				leg.RTPReceived < 5 || leg.WriteAttempts == 0 || leg.FirstRTPMs < 0 ||
				leg.FirstRTPMs > leg.LastRTPMs || leg.LastRTPMs > summary.DurationMs {
				t.Fatalf("unexpected media summary: %+v", summary)
			}
		}
	default:
		t.Fatal("missing media summary")
	}
}

func TestSinglePortHTTPAndWebRTCICETCPDemux(t *testing.T) {
	rawLn, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen tcp4: %v", err)
	}
	defer rawLn.Close()

	httpLn, iceTCPLn := SplitSinglePortTCP(rawLn)
	sharedAddr := rawLn.Addr().String()

	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte("SINGLE_PORT_HTTP_OK"))
	})
	httpSrv := &http.Server{Handler: mux}
	go func() { _ = httpSrv.Serve(httpLn) }()
	defer httpSrv.Close()

	// Server BridgeManager has NO UDP listener at all — ONLY the demuxed single-port ICE-TCP listener!
	mgr, err := NewBridgeManager(BridgeManagerConfig{
		TCPMuxListener: iceTCPLn,
	})
	if err != nil {
		t.Fatalf("NewBridgeManager(TCPMux-only): %v", err)
	}
	defer mgr.CloseAll()
	if mgr.BoundTCPPort() <= 0 {
		t.Fatalf("expected non-zero BoundTCPPort, got %d", mgr.BoundTCPPort())
	}

	// 1. Verify HTTP requests on the shared port succeed cleanly
	resp, err := http.Get("http://" + sharedAddr + "/healthz")
	if err != nil {
		t.Fatalf("HTTP GET on shared port failed: %v", err)
	}
	body, _ := io.ReadAll(resp.Body)
	_ = resp.Body.Close()
	if string(body) != "SINGLE_PORT_HTTP_OK" {
		t.Fatalf("unexpected HTTP body: %q", string(body))
	}

	// 2. Verify TCP-only WebRTC clients (simulating UDP-blocked Cloud Security Group) connect & stream Opus RTP over the exact same port!
	sess, err := mgr.GetOrCreateSession("call-icetcp-singleport")
	if err != nil {
		t.Fatal(err)
	}

	newTCPOnlyClient := func() *webrtc.PeerConnection {
		me := &webrtc.MediaEngine{}
		if err := me.RegisterCodec(webrtc.RTPCodecParameters{
			RTPCodecCapability: webrtc.RTPCodecCapability{
				MimeType:    webrtc.MimeTypeOpus,
				ClockRate:   48000,
				Channels:    2,
				SDPFmtpLine: OpusFmtp,
			},
			PayloadType: 111,
		}, webrtc.RTPCodecTypeAudio); err != nil {
			t.Fatal(err)
		}
		se := webrtc.SettingEngine{}
		se.SetIncludeLoopbackCandidate(true)
		se.SetNetworkTypes([]webrtc.NetworkType{webrtc.NetworkTypeTCP4})
		api := webrtc.NewAPI(webrtc.WithMediaEngine(me), webrtc.WithSettingEngine(se))
		pc, err := api.NewPeerConnection(webrtc.Configuration{})
		if err != nil {
			t.Fatal(err)
		}
		return pc
	}

	andPC := newTCPOnlyClient()
	defer andPC.Close()
	iosPC := newTCPOnlyClient()
	defer iosPC.Close()

	opusCap := webrtc.RTPCodecCapability{
		MimeType:    webrtc.MimeTypeOpus,
		ClockRate:   48000,
		Channels:    2,
		SDPFmtpLine: OpusFmtp,
	}
	andTrack, err := webrtc.NewTrackLocalStaticRTP(opusCap, "tcp-dl", "tcp-and")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := andPC.AddTrack(andTrack); err != nil {
		t.Fatal(err)
	}
	iosTrack, err := webrtc.NewTrackLocalStaticRTP(opusCap, "tcp-ul", "tcp-ios")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := iosPC.AddTrack(iosTrack); err != nil {
		t.Fatal(err)
	}

	var iosGot, andGot atomic.Uint64
	iosPC.OnTrack(func(r *webrtc.TrackRemote, _ *webrtc.RTPReceiver) {
		for {
			if _, _, err := r.ReadRTP(); err != nil {
				return
			}
			iosGot.Add(1)
		}
	})
	andPC.OnTrack(func(r *webrtc.TrackRemote, _ *webrtc.RTPReceiver) {
		for {
			if _, _, err := r.ReadRTP(); err != nil {
				return
			}
			andGot.Add(1)
		}
	})

	andOffer, err := andPC.CreateOffer(nil)
	if err != nil {
		t.Fatal(err)
	}
	if err := andPC.SetLocalDescription(andOffer); err != nil {
		t.Fatal(err)
	}
	andAns, err := sess.AcceptRemoteOffer(LegAndroid, andOffer.SDP)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(strings.ToLower(andAns), "tcptype passive") {
		t.Fatalf("expected server SDP answer to include passive ICE-TCP host candidate on shared port, got:\n%s", andAns)
	}
	if err := andPC.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeAnswer, SDP: andAns}); err != nil {
		t.Fatal(err)
	}

	srvOffer, err := sess.CreateServerOffer(LegIOS, false)
	if err != nil {
		t.Fatal(err)
	}
	if err := iosPC.SetRemoteDescription(webrtc.SessionDescription{Type: webrtc.SDPTypeOffer, SDP: srvOffer}); err != nil {
		t.Fatal(err)
	}
	iosAns, err := iosPC.CreateAnswer(nil)
	if err != nil {
		t.Fatal(err)
	}
	if err := iosPC.SetLocalDescription(iosAns); err != nil {
		t.Fatal(err)
	}
	if err := sess.AcceptRemoteAnswer(LegIOS, iosAns.SDP); err != nil {
		t.Fatal(err)
	}

	deadline := time.Now().Add(8 * time.Second)
	seq := uint16(1)
	ts := uint32(960)
	for time.Now().Before(deadline) {
		pkt := &rtp.Packet{
			Header:  rtp.Header{Version: 2, PayloadType: 111, SequenceNumber: seq, Timestamp: ts, SSRC: 0xAABBCCDD},
			Payload: []byte{0xf8, 0xff, 0xfe, 0x01, 0x02},
		}
		_ = andTrack.WriteRTP(pkt)
		pkt2 := *pkt
		pkt2.SSRC = 0xEEFF0011
		_ = iosTrack.WriteRTP(&pkt2)
		seq++
		ts += 960
		if iosGot.Load() >= 5 && andGot.Load() >= 5 {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	if iosGot.Load() < 5 || andGot.Load() < 5 {
		t.Fatalf("ICE-TCP single-port RTP relay failed: iosGot=%d andGot=%d", iosGot.Load(), andGot.Load())
	}
	for _, leg := range []Leg{LegAndroid, LegIOS} {
		if got := sess.MediaProtocol(leg); got != "tcp" {
			t.Fatalf("%s selected protocol = %q, want tcp", leg, got)
		}
	}
}
