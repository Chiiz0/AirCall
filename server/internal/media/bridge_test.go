package media

import (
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

	// Spin up simulated Android and iOS Pion PeerConnections connected through BridgeManager.
	var (
		androidClientPC *webrtc.PeerConnection
		iosClientPC     *webrtc.PeerConnection
	)

	mgr, err := NewBridgeManager(BridgeManagerConfig{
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
			if leg == LegAndroid && androidClientPC != nil {
				_ = androidClientPC.AddICECandidate(init)
			} else if leg == LegIOS && iosClientPC != nil {
				_ = iosClientPC.AddICECandidate(init)
			}
		},
	})
	if err != nil {
		t.Fatalf("NewBridgeManager: %v", err)
	}
	defer mgr.CloseAll()

	sess, err := mgr.GetOrCreateSession("call-webrtc-001")
	if err != nil {
		t.Fatalf("GetOrCreateSession: %v", err)
	}

	clientAPI := mgr.api
	androidClientPC, err = clientAPI.NewPeerConnection(webrtc.Configuration{})
	if err != nil {
		t.Fatalf("new androidClientPC: %v", err)
	}
	defer androidClientPC.Close()

	iosClientPC, err = clientAPI.NewPeerConnection(webrtc.Configuration{})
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
	if err := androidClientPC.SetRemoteDescription(webrtc.SessionDescription{
		Type: webrtc.SDPTypeAnswer,
		SDP:  andAnswerSDP,
	}); err != nil {
		t.Fatal(err)
	}

	// 2. Negotiate iOS Leg (Server Pre-Negotiated Offer -> Client Answer)
	srvIOSOfferSDP, err := sess.CreateServerOffer(LegIOS, false)
	if err != nil {
		t.Fatalf("CreateServerOffer(iOS): %v", err)
	}
	if err := iosClientPC.SetRemoteDescription(webrtc.SessionDescription{
		Type: webrtc.SDPTypeOffer,
		SDP:  srvIOSOfferSDP,
	}); err != nil {
		t.Fatal(err)
	}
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
}
