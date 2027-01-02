package signaling

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/cellbridge/server/internal/diagnostics"
	"github.com/cellbridge/server/internal/media"
	"github.com/cellbridge/server/internal/pb"
	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
	"github.com/cellbridge/server/internal/store"
	"github.com/gorilla/websocket"
	"github.com/pion/rtp"
	"github.com/pion/webrtc/v4"
)

func TestDualNodeCNGlobalCrossConnectedFederationAndZeroTranscodeRTP(t *testing.T) {
	testDualNodeFederation(t, "", "")
}

func TestDualNodeCNGlobalHybridQUICFallback(t *testing.T) {
	testDualNodeFederation(t, "127.0.0.1:0", "127.0.0.1:0")
}

func TestDualNodeCNGlobalQUICWithWSSOnlyPeer(t *testing.T) {
	// A rolling upgrade must keep using legacy WSS frames until both sides opt in.
	testDualNodeFederation(t, "127.0.0.1:0", "")
}

func testDualNodeFederation(t *testing.T, cnQUICListen, glQUICListen string) {
	hybrid := cnQUICListen != "" && glQUICListen != ""
	newRecorder := func(region string) (*diagnostics.Recorder, string) {
		dir := t.TempDir()
		r, err := diagnostics.Open(dir, region, 7, nil)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(r.Close)
		return r, dir
	}
	glDiag, glDir := newRecorder("global")
	cnDiag, cnDir := newRecorder("cn")

	// 1. Mint shared Cluster Root CA, node TLS certs, peer mTLS certs, Android mTLS cert & iOS Ed25519 JWT
	secBundle, err := GenerateSecurityBundle([]string{"127.0.0.1", "localhost"})
	if err != nil {
		t.Fatalf("GenerateSecurityBundle: %v", err)
	}
	cnPeerCert, cnPeerKey, err := MintClusterPeerCert(secBundle.CAPEM, secBundle.CAKeyPEM, "cn")
	if err != nil {
		t.Fatalf("MintClusterPeerCert(cn): %v", err)
	}
	glPeerCert, glPeerKey, err := MintClusterPeerCert(secBundle.CAPEM, secBundle.CAKeyPEM, "global")
	if err != nil {
		t.Fatalf("MintClusterPeerCert(global): %v", err)
	}

	// Spin up Global Server first (listener TLS 1.3 with VerifyClientCertIfGiven)
	glStore, err := store.Open(filepath.Join(t.TempDir(), "global.sqlite"))
	if err != nil {
		t.Fatalf("open global store: %v", err)
	}
	defer glStore.Close()

	var glHub *Hub
	glMedia, err := media.NewBridgeManager(media.BridgeManagerConfig{
		Diagnostics:   glDiag.Record,
		UDPListenAddr: "127.0.0.1:0",
		OnLocalICE: func(callID string, leg media.Leg, ice *bridgev1.RtcIce) {
			if glHub != nil {
				glHub.HandleLocalICE(callID, leg, ice)
			}
		},
		OnTrackRTP: func(callID string, fromLeg media.Leg, rawRTP []byte) {
			if glHub != nil {
				glHub.ForwardLocalTrackRTP(callID, fromLeg, rawRTP)
			}
		},
	})
	if err != nil {
		t.Fatalf("glMedia: %v", err)
	}
	defer glMedia.CloseAll()

	iosPubBytes, _ := decodeBase64ForTest(secBundle.IOSPublicKeyB64)
	glHub = NewHub(HubConfig{
		Diagnostics: glDiag,
		Auth: AuthConfig{
			RequireAndroidMTLS: true,
			IOSPublicKey:       iosPubBytes,
		},
		Cluster: ClusterConfig{
			NodeID:             "global",
			Region:             "global",
			AdvertisedHostPort: "global.bridge.test:8443",
			PeerQUICListen:     glQUICListen,
			CAPEM:              secBundle.CAPEM,
			PeerCertPEM:        glPeerCert,
			PeerKeyPEM:         glPeerKey,
		},
		Store: glStore,
		Media: glMedia,
	})
	defer glHub.Close()

	srvTLS, err := BuildServerTLSConfig(secBundle.ServerCertPEM, secBundle.ServerKeyPEM, secBundle.CAPEM, false)
	if err != nil {
		t.Fatalf("BuildServerTLSConfig: %v", err)
	}

	glMux := http.NewServeMux()
	glMux.HandleFunc("/ws", glHub.ServeWS)
	glMux.HandleFunc("/ws/peer", glHub.ServePeerWS)
	glSrv := httptest.NewUnstartedServer(glMux)
	glSrv.TLS = srvTLS
	glSrv.StartTLS()
	defer glSrv.Close()

	glPeerWSURL := "wss://" + strings.TrimPrefix(glSrv.URL, "https://") + "/ws/peer"
	glClientWSURL := "wss://" + strings.TrimPrefix(glSrv.URL, "https://") + "/ws"

	// Security assertion: Android device mTLS certificate MUST be rejected on /ws/peer!
	caPool := x509.NewCertPool()
	caPool.AppendCertsFromPEM(secBundle.CAPEM)
	andCertPair, _ := tls.X509KeyPair(secBundle.AndroidCertPEM, secBundle.AndroidKeyPEM)
	unauthorizedDialer := websocket.Dialer{
		TLSClientConfig: &tls.Config{
			MinVersion:   tls.VersionTLS13,
			RootCAs:      caPool,
			Certificates: []tls.Certificate{andCertPair},
		},
	}
	if badConn, badResp, badErr := unauthorizedDialer.Dial(glPeerWSURL, nil); badErr == nil {
		_ = badConn.Close()
		t.Fatalf("SECURITY VIOLATION: Android client cert was accepted on /ws/peer!")
	} else if badResp != nil && badResp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 on /ws/peer with Android cert, got %d", badResp.StatusCode)
	}

	// Spin up CN Server dialing Global Server's /ws/peer trunk!
	cnStore, err := store.Open(filepath.Join(t.TempDir(), "cn.sqlite"))
	if err != nil {
		t.Fatalf("open cn store: %v", err)
	}
	defer cnStore.Close()

	var cnHub *Hub
	cnMedia, err := media.NewBridgeManager(media.BridgeManagerConfig{
		Diagnostics:   cnDiag.Record,
		UDPListenAddr: "127.0.0.1:0",
		OnLocalICE: func(callID string, leg media.Leg, ice *bridgev1.RtcIce) {
			if cnHub != nil {
				cnHub.HandleLocalICE(callID, leg, ice)
			}
		},
		OnTrackRTP: func(callID string, fromLeg media.Leg, rawRTP []byte) {
			if cnHub != nil {
				cnHub.ForwardLocalTrackRTP(callID, fromLeg, rawRTP)
			}
		},
	})
	if err != nil {
		t.Fatalf("cnMedia: %v", err)
	}
	defer cnMedia.CloseAll()

	cnHub = NewHub(HubConfig{
		Diagnostics: cnDiag,
		Auth: AuthConfig{
			RequireAndroidMTLS: true,
			IOSPublicKey:       iosPubBytes,
		},
		Cluster: ClusterConfig{
			NodeID:             "cn",
			Region:             "cn",
			AdvertisedHostPort: "cn.bridge.test:8443",
			PeerURL:            glPeerWSURL,
			PeerQUICListen:     cnQUICListen,
			CAPEM:              secBundle.CAPEM,
			PeerCertPEM:        cnPeerCert,
			PeerKeyPEM:         cnPeerKey,
		},
		Store: cnStore,
		Media: cnMedia,
	})
	defer cnHub.Close()

	cnMux := http.NewServeMux()
	cnMux.HandleFunc("/ws", cnHub.ServeWS)
	cnMux.HandleFunc("/ws/peer", cnHub.ServePeerWS)
	cnSrv := httptest.NewUnstartedServer(cnMux)
	cnSrv.TLS = srvTLS
	cnSrv.StartTLS()
	defer cnSrv.Close()
	cnClientWSURL := "wss://" + strings.TrimPrefix(cnSrv.URL, "https://") + "/ws"

	// Wait for CN <-> Global mTLS peer handshake & dynamic alternate host discovery
	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		if cnHub.AlternatePublicHostPort() == "global.bridge.test:8443" &&
			glHub.AlternatePublicHostPort() == "cn.bridge.test:8443" {
			break
		}
		time.Sleep(30 * time.Millisecond)
	}
	if cnHub.AlternatePublicHostPort() != "global.bridge.test:8443" ||
		glHub.AlternatePublicHostPort() != "cn.bridge.test:8443" {
		t.Fatalf("peer handshake host discovery failed: cnAlt=%q glAlt=%q",
			cnHub.AlternatePublicHostPort(), glHub.AlternatePublicHostPort())
	}

	waitForAudioTransport := func(want string) {
		t.Helper()
		until := time.Now().Add(6 * time.Second)
		for {
			cn, gl := cnHub.RuntimeStatus(), glHub.RuntimeStatus()
			if cn["peer_connected"] == true && gl["peer_connected"] == true &&
				cn["peer_audio_transport"] == want && gl["peer_audio_transport"] == want {
				return
			}
			if time.Now().After(until) {
				t.Fatalf("expected both peer audio transports to be %s, CN=%v Global=%v", want, cn, gl)
			}
			time.Sleep(25 * time.Millisecond)
		}
	}
	probeReplies := func(h *Hub) uint64 {
		n, _ := h.RuntimeStatus()["peer_quic_probes_received"].(uint64)
		return n
	}
	if hybrid {
		waitForAudioTransport("quic")
		// Let both nodes complete another probe at the slower idle cadence
		// before the call begins. The path must stay ready in the meantime.
		cnIdle, glIdle := probeReplies(cnHub), probeReplies(glHub)
		until := time.Now().Add(4 * time.Second)
		for probeReplies(cnHub) <= cnIdle || probeReplies(glHub) <= glIdle {
			if time.Now().After(until) || cnHub.RuntimeStatus()["peer_audio_transport"] != "quic" ||
				glHub.RuntimeStatus()["peer_audio_transport"] != "quic" {
				t.Fatalf("QUIC did not stay ready during idle probes, CN=%v Global=%v", cnHub.RuntimeStatus(), glHub.RuntimeStatus())
			}
			time.Sleep(25 * time.Millisecond)
		}
	} else {
		waitForAudioTransport("wss")
	}

	// 2. Connect Android Gateway to CN Node, and iPhone Client to Global Node!
	andConn, _, err := unauthorizedDialer.Dial(cnClientWSURL+"?role=android&device_id=oneplus-cn", nil)
	if err != nil {
		t.Fatalf("dial Android -> CN: %v", err)
	}
	defer andConn.Close()

	iosDialer := websocket.Dialer{
		TLSClientConfig: &tls.Config{
			MinVersion: tls.VersionTLS13,
			RootCAs:    caPool,
		},
	}
	iosHdr := http.Header{}
	iosHdr.Set("Authorization", "Bearer "+secBundle.IOSJWT)
	iosConn, _, err := iosDialer.Dial(glClientWSURL+"?role=ios&device_id=iphone-global&format=json", iosHdr)
	if err != nil {
		t.Fatalf("dial iOS -> Global: %v", err)
	}
	defer iosConn.Close()

	// Wait until Global Node knows Android is online via CN Node!
	deadline = time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if glHub.isAndroidOnline() {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	if !glHub.isAndroidOnline() {
		t.Fatalf("expected Global Node to see Android online via CN peer trunk")
	}

	readIOSEnv := func(wantType string) *bridgev1.Envelope {
		_ = iosConn.SetReadDeadline(time.Now().Add(3 * time.Second))
		for {
			_, raw, rErr := iosConn.ReadMessage()
			if rErr != nil {
				t.Fatalf("iOS waiting for %s: %v", wantType, rErr)
			}
			env, dErr := pb.DecodeEnvelope(raw, pb.WireFormatJSON)
			if dErr == nil && env.Type == wantType {
				return env
			}
		}
	}

	readAndroidEnv := func(wantType string) *bridgev1.Envelope {
		_ = andConn.SetReadDeadline(time.Now().Add(3 * time.Second))
		for {
			_, raw, rErr := andConn.ReadMessage()
			if rErr != nil {
				t.Fatalf("Android waiting for %s: %v", wantType, rErr)
			}
			env, dErr := pb.DecodeEnvelope(raw, pb.WireFormatProtobuf)
			if dErr == nil && env.Type == wantType {
				return env
			}
		}
	}

	// 3. Cross-Node Inbound SMS: Android @ CN -> CN Server -> mTLS Trunk -> Global Server -> iPhone @ Global!
	inSMS := &bridgev1.Envelope{
		Seq:  1,
		Type: "sms.inbound",
		Payload: &bridgev1.Envelope_SmsInbound{
			SmsInbound: &bridgev1.SmsInbound{
				MsgId:  "sms-cross-1",
				SubId:  2,
				Sender: "95555",
				Body:   "【招商银行】验证码 612904",
			},
		},
	}
	inBytes, _ := pb.EncodeEnvelope(inSMS, pb.WireFormatProtobuf)
	if err := andConn.WriteMessage(websocket.BinaryMessage, inBytes); err != nil {
		t.Fatalf("write inbound SMS on CN: %v", err)
	}
	_ = readAndroidEnv("sms.ack")
	rxSMS := readIOSEnv("sms.inbound")
	if rxSMS.GetSmsInbound().GetBody() != "【招商银行】验证码 612904" {
		t.Fatal("unexpected cross-node SMS body on Global iOS")
	}

	// 4. Cross-Node Outbound Call + Zero-Transcode Opus RTP Trunk Relay:
	//    iPhone @ Global -> Global Server -> mTLS Trunk -> CN Server -> Android @ CN
	const callID = "call-cross-cn-global-1"
	iosPC, iosTrack := createTestOpusPeer(t)
	defer iosPC.Close()
	iosOffer, err := iosPC.CreateOffer(nil)
	if err != nil {
		t.Fatalf("iosPC.CreateOffer: %v", err)
	}
	iosGather := webrtc.GatheringCompletePromise(iosPC)
	if err := iosPC.SetLocalDescription(iosOffer); err != nil {
		t.Fatalf("iosPC.SetLocalDescription: %v", err)
	}
	<-iosGather

	dialEnv := &bridgev1.Envelope{
		Seq:  2,
		Type: "call.dial",
		Payload: &bridgev1.Envelope_CallDial{
			CallDial: &bridgev1.CallDial{
				CallId:       callID,
				SubId:        2,
				CalleeNumber: "+8618165251159",
				SdpOffer:     iosPC.LocalDescription().SDP,
			},
		},
	}
	writeEnv(t, iosConn, dialEnv, pb.WireFormatJSON)

	// Global Server answers iOS WebRTC locally, while CN Server generates CN-local SDP Offer for Android!
	iosAnsEnv := readIOSEnv("rtc.sdp")
	if err := iosPC.SetRemoteDescription(webrtc.SessionDescription{
		Type: webrtc.SDPTypeAnswer,
		SDP:  iosAnsEnv.GetRtcSdp().GetSdp(),
	}); err != nil {
		t.Fatalf("iosPC.SetRemoteDescription: %v", err)
	}

	dial := readAndroidEnv("call.dial").GetCallDial()
	if dial.GetCallId() != callID || dial.GetCalleeNumber() != dialEnv.GetCallDial().GetCalleeNumber() || dial.GetSdpOffer() == "" {
		t.Fatal("Android on CN did not receive cross-node call.dial with CN SDP offer")
	}

	andPC, andTrack := createTestOpusPeer(t)
	defer andPC.Close()
	// Use distinct payloads so a loopback cannot pass as a cross-node relay.
	uplink := []byte{0xF8, 0xFF, 0xFE, 0x10, 0x20}
	downlink := []byte{0xF8, 0xFF, 0xFE, 0x30, 0x40}
	andRxCh := receiveFederatedRTP(andPC, uplink)
	iosRxCh := receiveFederatedRTP(iosPC, downlink)

	if err := andPC.SetRemoteDescription(webrtc.SessionDescription{
		Type: webrtc.SDPTypeOffer,
		SDP:  dial.GetSdpOffer(),
	}); err != nil {
		t.Fatalf("andPC.SetRemoteDescription: %v", err)
	}
	andAns, err := andPC.CreateAnswer(nil)
	if err != nil {
		t.Fatalf("andPC.CreateAnswer: %v", err)
	}
	andGather := webrtc.GatheringCompletePromise(andPC)
	if err := andPC.SetLocalDescription(andAns); err != nil {
		t.Fatalf("andPC.SetLocalDescription: %v", err)
	}
	<-andGather

	writeEnv(t, andConn, &bridgev1.Envelope{
		Seq:  3,
		Type: "rtc.sdp",
		Payload: &bridgev1.Envelope_RtcSdp{
			RtcSdp: &bridgev1.RtcSdp{
				CallId:  callID,
				SdpType: bridgev1.SdpType_SDP_TYPE_ANSWER,
				Sdp:     andPC.LocalDescription().SDP,
			},
		},
	}, pb.WireFormatProtobuf)

	// Ignore duplicates and packets still in flight from the preceding call state.
	seq := uint16(100)
	pump := func(stage string, want int) {
		t.Helper()
		lastAndroid, lastIOS := seq, seq
		gotAndroid, gotIOS := 0, 0
		tick := time.NewTicker(20 * time.Millisecond)
		defer tick.Stop()
		timeout := time.NewTimer(5 * time.Second)
		defer timeout.Stop()
		for gotAndroid < want || gotIOS < want {
			select {
			case <-timeout.C:
				t.Fatalf("%s RTP stalled: Android=%d iOS=%d, want at least %d valid packets each", stage, gotAndroid, gotIOS, want)
			case n := <-andRxCh:
				if n > lastAndroid {
					lastAndroid = n
					gotAndroid++
				}
			case n := <-iosRxCh:
				if n > lastIOS {
					lastIOS = n
					gotIOS++
				}
			case <-tick.C:
				seq++
				pkt := rtp.Packet{
					Header: rtp.Header{
						Version:        2,
						PayloadType:    111,
						SequenceNumber: seq,
						Timestamp:      uint32(seq) * 960,
						SSRC:           0x11223344,
					},
					Payload: uplink,
				}
				if err := iosTrack.WriteRTP(&pkt); err != nil {
					t.Fatalf("%s iOS WriteRTP: %v", stage, err)
				}
				pkt.SSRC = 0x55667788
				pkt.Payload = downlink
				if err := andTrack.WriteRTP(&pkt); err != nil {
					t.Fatalf("%s Android WriteRTP: %v", stage, err)
				}
			}
		}
	}

	pump("DIALING", 15)
	writeEnv(t, andConn, &bridgev1.Envelope{
		Seq:  4,
		Type: "call.state_changed",
		Payload: &bridgev1.Envelope_CallStateChanged{
			CallStateChanged: &bridgev1.CallStateChanged{CallId: callID, State: bridgev1.CallState_CALL_STATE_ACTIVE},
		},
	}, pb.WireFormatProtobuf)
	active := readIOSEnv("call.state_changed").GetCallStateChanged()
	if active.GetCallId() != callID || active.GetState() != bridgev1.CallState_CALL_STATE_ACTIVE {
		t.Fatal("iOS did not receive ACTIVE for the dialed call")
	}
	// Exercise both directions past the first second (50 packets) after answer.
	cnProbes, glProbes := probeReplies(cnHub), probeReplies(glHub)
	pump("ACTIVE", 80)

	cn, gl := cnHub.peerAudioSnapshot(callID), glHub.peerAudioSnapshot(callID)
	if hybrid {
		// A 1.6 s media window should see many more than one idle probe.
		if probeReplies(cnHub) < cnProbes+4 || probeReplies(glHub) < glProbes+4 {
			t.Fatalf("active call did not resume fast QUIC probes, CN=%v Global=%v", cnHub.RuntimeStatus(), glHub.RuntimeStatus())
		}
		if cn.AndroidToIOS.QUICSent < 15 || gl.AndroidToIOS.QUICReceived < 15 ||
			gl.IOSToAndroid.QUICSent < 15 || cn.IOSToAndroid.QUICReceived < 15 {
			t.Fatalf("expected bidirectional QUIC RTP, CN=%+v Global=%+v", cn, gl)
		}

		// Disable QUIC on just one end. Neither the authenticated WSS connection
		// nor the two WebRTC client connections should need to be replaced.
		currentPeer := func(h *Hub) *clusterPeerConn {
			h.mu.RLock()
			defer h.mu.RUnlock()
			return h.clusterPeer
		}
		waitForAudioTransport("quic")
		cnPeer, glPeer := currentPeer(cnHub), currentPeer(glHub)
		if cnPeer == nil || glPeer == nil {
			t.Fatal("lost WSS connection before QUIC shutdown")
		}
		cnPeer.quic.stop()
		waitForAudioTransport("wss")
		cn, gl = cnHub.peerAudioSnapshot(callID), glHub.peerAudioSnapshot(callID)
		pump("ACTIVE after QUIC shutdown", 20)
		if currentPeer(cnHub) != cnPeer || currentPeer(glHub) != glPeer {
			t.Fatal("WSS peer connection changed during audio fallback")
		}
		// Only count new WSS frames. The pump verifies fresh RTP sequence
		// numbers and payloads at the other end of each WebRTC connection.
		sentOverWSS := func(before, after peerAudioDirectionSnapshot) bool {
			return after.Sent > before.Sent && after.Sent > after.QUICSent && after.QUICSent == before.QUICSent
		}
		afterCN, afterGL := cnHub.peerAudioSnapshot(callID), glHub.peerAudioSnapshot(callID)
		if !sentOverWSS(cn.AndroidToIOS, afterCN.AndroidToIOS) || !sentOverWSS(gl.IOSToAndroid, afterGL.IOSToAndroid) {
			t.Fatalf("expected WSS RTP after fallback, CN=%+v -> %+v Global=%+v -> %+v",
				cn.AndroidToIOS, afterCN.AndroidToIOS, gl.IOSToAndroid, afterGL.IOSToAndroid)
		}
	} else {
		if cn.AndroidToIOS.QUICSent != 0 || gl.AndroidToIOS.QUICReceived != 0 ||
			gl.IOSToAndroid.QUICSent != 0 || cn.IOSToAndroid.QUICReceived != 0 {
			t.Fatalf("unexpected QUIC traffic without mutual support, CN=%+v Global=%+v", cn, gl)
		}
		if cnQUICListen != "" && cnHub.RuntimeStatus()["peer_quic_state"] != "unsupported" {
			t.Fatalf("CN did not recognize the WSS-only peer: %v", cnHub.RuntimeStatus())
		}
	}

	// Diagnostics follow the same authenticated path, preserving optional zeros
	// through binary Android, federated protobuf and the iPhone JSON codec.
	zero := int32(0)
	phase, gap := "active", int32(1250)
	writeEnv(t, andConn, qualityEnvelope(&bridgev1.CallQuality{
		CallId: callID, Source: "android", PacketsLost: &zero, Phase: &phase, RxGapMs: &gap, TxSkipped: &zero,
	}), pb.WireFormatProtobuf)
	got := make(map[string]*bridgev1.CallQuality)
	for range 3 {
		env := readIOSEnv("call.quality")
		q := env.GetCallQuality()
		if q.GetCallId() != callID || q.GetPhase() != phase || env.GetSenderRole() != bridgev1.DeviceRole_DEVICE_ROLE_SERVER {
			t.Fatal("misrouted quality report")
		}
		got[q.Source] = q
	}
	if q := got["android"]; q == nil || q.PacketsLost == nil || q.RttMs != nil || q.TxSkipped == nil || q.GetRxGapMs() != gap {
		t.Fatal("lost measured zero or invented RTT")
	}
	for _, source := range []string{"relay_android", "relay_ios"} {
		q := got[source]
		if q.GetPacketsSent() < 1 || q.GetPacketsReceived() < 1 || q.Dropped == nil {
			t.Fatalf("%s missing RTP counters: %v", source, q)
		}
	}
	nodes := map[string]*Hub{"CN": cnHub, "Global": glHub}
	for node, hub := range nodes {
		hub.mu.RLock()
		call := hub.calls[callID]
		isActive := call != nil && call.state == bridgev1.CallState_CALL_STATE_ACTIVE && call.answeredAtMs > 0
		hub.mu.RUnlock()
		if !isActive {
			t.Fatalf("%s did not retain ACTIVE state after answer", node)
		}
	}

	const reason = bridgev1.HangupReason_HANGUP_REASON_IOS_HANGUP
	writeEnv(t, iosConn, &bridgev1.Envelope{
		Seq:  3,
		Type: "call.hangup",
		Payload: &bridgev1.Envelope_CallHangup{
			CallHangup: &bridgev1.CallHangup{CallId: callID, Reason: reason},
		},
	}, pb.WireFormatJSON)
	ended := readAndroidEnv("call.hangup").GetCallHangup()
	if ended.GetCallId() != callID || ended.GetReason() != reason {
		t.Fatal("Android did not receive the iOS hangup for the dialed call")
	}
	for node, hub := range nodes {
		if _, exists := hub.cfg.Media.GetSession(callID); exists || hub.RuntimeStatus()["active_calls"] != 0 {
			t.Fatalf("%s retained a call or media session after hangup", node)
		}
	}

	// Read the two private timelines while both nodes are live. A local leg
	// must have a selected pair, quality samples and a final RTP summary.
	for region, dir := range map[string]string{"cn": cnDir, "global": glDir} {
		var b bytes.Buffer
		waitFor(t, region+" retained call diagnostics", func() bool {
			b.Reset()
			return diagnostics.Export(&b, dir, diagnostics.Trace(callID)) == nil && strings.Contains(b.String(), `"event":"media_summary"`) && strings.Contains(b.String(), "CALL_STATE_ENDED")
		})
		body := b.String()
		want := []string{`"region":"` + region + `"`, `"event":"outbound_start"`, `"event":"media_setup"`, `"event":"dial_dispatch"`, `"event":"ice_pair"`, `"event":"peer_audio"`, "CALL_STATE_ACTIVE"}
		if region == "cn" {
			want = append(want, `"event":"android_quality"`, `"event":"relay_android_quality"`, `"packets_lost":0`, `"rx_gap_ms":1250`, `"tx_skipped":0`)
		} else {
			want = append(want, `"event":"relay_ios_quality"`)
		}
		for _, v := range want {
			if !strings.Contains(body, v) {
				t.Errorf("%s missing diagnostic %s", region, v)
			}
		}
		for _, v := range []string{callID, dialEnv.GetCallDial().GetCalleeNumber(), "a=ice-", "candidate:", "127.0.0.1", "call_id"} {
			if strings.Contains(body, v) {
				t.Errorf("%s leaked signaling data", region)
			}
		}
	}

	// Verify single-use enrollment token synchronization across CN <-> Global!
	code, _ := GenerateEnrollmentCode()
	_ = cnStore.CreateEnrollmentToken(context.Background(), code, "cluster-sync-test", 15*time.Minute)
	cnHub.TriggerClusterStateSync(context.Background())
	time.Sleep(150 * time.Millisecond)

	redeemedOnGlobal, err := glStore.RedeemEnrollmentToken(context.Background(), code, "ios")
	if err != nil || !redeemedOnGlobal {
		t.Fatalf("expected pairing code minted on CN to be redeemable on Global, redeemed=%v err=%v", redeemedOnGlobal, err)
	}
}

func receiveFederatedRTP(pc *webrtc.PeerConnection, wantPayload []byte) <-chan uint16 {
	received := make(chan uint16, 16)
	pc.OnTrack(func(tr *webrtc.TrackRemote, _ *webrtc.RTPReceiver) {
		for {
			pkt, _, err := tr.ReadRTP()
			if err != nil {
				return
			}
			if pkt.Timestamp != uint32(pkt.SequenceNumber)*960 || !bytes.Equal(pkt.Payload, wantPayload) {
				continue
			}
			select {
			case received <- pkt.SequenceNumber:
			default:
			}
		}
	})
	return received
}

func createTestOpusPeer(t *testing.T) (*webrtc.PeerConnection, *webrtc.TrackLocalStaticRTP) {
	t.Helper()
	me := &webrtc.MediaEngine{}
	_ = me.RegisterCodec(webrtc.RTPCodecParameters{
		RTPCodecCapability: webrtc.RTPCodecCapability{
			MimeType:    webrtc.MimeTypeOpus,
			ClockRate:   48000,
			Channels:    2,
			SDPFmtpLine: media.OpusFmtp,
		},
		PayloadType: 111,
	}, webrtc.RTPCodecTypeAudio)
	se := webrtc.SettingEngine{}
	se.SetIncludeLoopbackCandidate(true)
	api := webrtc.NewAPI(webrtc.WithMediaEngine(me), webrtc.WithSettingEngine(se))
	pc, err := api.NewPeerConnection(webrtc.Configuration{})
	if err != nil {
		t.Fatalf("NewPeerConnection: %v", err)
	}
	track, err := webrtc.NewTrackLocalStaticRTP(webrtc.RTPCodecCapability{
		MimeType:    webrtc.MimeTypeOpus,
		ClockRate:   48000,
		Channels:    2,
		SDPFmtpLine: media.OpusFmtp,
	}, "audio", "stream")
	if err != nil {
		t.Fatalf("NewTrackLocalStaticRTP: %v", err)
	}
	_, _ = pc.AddTrack(track)
	return pc, track
}

func decodeBase64ForTest(s string) ([]byte, error) {
	return base64.StdEncoding.DecodeString(s)
}
