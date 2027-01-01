package signaling

import (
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

	"github.com/cellbridge/server/internal/media"
	"github.com/cellbridge/server/internal/pb"
	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
	"github.com/cellbridge/server/internal/store"
	"github.com/gorilla/websocket"
	"github.com/pion/rtp"
	"github.com/pion/webrtc/v4"
)

func TestDualNodeCNGlobalCrossConnectedFederationAndZeroTranscodeRTP(t *testing.T) {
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
		Auth: AuthConfig{
			RequireAndroidMTLS: true,
			IOSPublicKey:       iosPubBytes,
		},
		Cluster: ClusterConfig{
			NodeID:             "global",
			Region:             "global",
			AdvertisedHostPort: "global.bridge.test:8443",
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
		Auth: AuthConfig{
			RequireAndroidMTLS: true,
			IOSPublicKey:       iosPubBytes,
		},
		Cluster: ClusterConfig{
			NodeID:             "cn",
			Region:             "cn",
			AdvertisedHostPort: "cn.bridge.test:8443",
			PeerURL:            glPeerWSURL,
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
	for time.Now().Before(time.Now().Add(2 * time.Second)) {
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
		t.Fatalf("unexpected cross-node SMS body on Global iOS: %+v", rxSMS)
	}

	// 4. Cross-Node Outbound Call + Zero-Transcode Opus RTP Trunk Relay:
	//    iPhone @ Global dials "+8618165251159" -> Global Server -> mTLS Trunk -> CN Server -> Android @ CN!
	iosPC, iosTrack := createTestOpusPeer(t)
	defer iosPC.Close()
	iosOffer, err := iosPC.CreateOffer(nil)
	if err != nil {
		t.Fatalf("iosPC.CreateOffer: %v", err)
	}
	iosGather := webrtc.GatheringCompletePromise(iosPC)
	_ = iosPC.SetLocalDescription(iosOffer)
	<-iosGather

	dialEnv := &bridgev1.Envelope{
		Seq:  2,
		Type: "call.dial",
		Payload: &bridgev1.Envelope_CallDial{
			CallDial: &bridgev1.CallDial{
				CallId:       "call-cross-cn-global-1",
				SubId:        2,
				CalleeNumber: "+8618165251159",
				SdpOffer:     iosPC.LocalDescription().SDP,
			},
		},
	}
	dialJSON, _ := pb.EncodeEnvelope(dialEnv, pb.WireFormatJSON)
	if err := iosConn.WriteMessage(websocket.TextMessage, dialJSON); err != nil {
		t.Fatalf("write call.dial on Global: %v", err)
	}

	// Global Server answers iOS WebRTC locally, while CN Server generates CN-local SDP Offer for Android!
	iosAnsEnv := readIOSEnv("rtc.sdp")
	if err := iosPC.SetRemoteDescription(webrtc.SessionDescription{
		Type: webrtc.SDPTypeAnswer,
		SDP:  iosAnsEnv.GetRtcSdp().GetSdp(),
	}); err != nil {
		t.Fatalf("iosPC.SetRemoteDescription: %v", err)
	}

	andDialEnv := readAndroidEnv("call.dial")
	if andDialEnv.GetCallDial().GetCalleeNumber() != "+8618165251159" || andDialEnv.GetCallDial().GetSdpOffer() == "" {
		t.Fatalf("Android on CN did not receive cross-node call.dial with CN SDP Offer: %+v", andDialEnv)
	}

	andPC, andTrack := createTestOpusPeer(t)
	defer andPC.Close()
	andRxCh := make(chan uint16, 16)
	andPC.OnTrack(func(tr *webrtc.TrackRemote, _ *webrtc.RTPReceiver) {
		for {
			pkt, _, rErr := tr.ReadRTP()
			if rErr != nil {
				return
			}
			select {
			case andRxCh <- pkt.SequenceNumber:
			default:
			}
		}
	})
	iosRxCh := make(chan uint16, 16)
	iosPC.OnTrack(func(tr *webrtc.TrackRemote, _ *webrtc.RTPReceiver) {
		for {
			pkt, _, rErr := tr.ReadRTP()
			if rErr != nil {
				return
			}
			select {
			case iosRxCh <- pkt.SequenceNumber:
			default:
			}
		}
	})

	if err := andPC.SetRemoteDescription(webrtc.SessionDescription{
		Type: webrtc.SDPTypeOffer,
		SDP:  andDialEnv.GetCallDial().GetSdpOffer(),
	}); err != nil {
		t.Fatalf("andPC.SetRemoteDescription: %v", err)
	}
	andAns, err := andPC.CreateAnswer(nil)
	if err != nil {
		t.Fatalf("andPC.CreateAnswer: %v", err)
	}
	andGather := webrtc.GatheringCompletePromise(andPC)
	_ = andPC.SetLocalDescription(andAns)
	<-andGather

	andSdpBytes, _ := pb.EncodeEnvelope(&bridgev1.Envelope{
		Seq:  3,
		Type: "rtc.sdp",
		Payload: &bridgev1.Envelope_RtcSdp{
			RtcSdp: &bridgev1.RtcSdp{
				CallId:  "call-cross-cn-global-1",
				SdpType: bridgev1.SdpType_SDP_TYPE_ANSWER,
				Sdp:     andPC.LocalDescription().SDP,
			},
		},
	}, pb.WireFormatProtobuf)
	_ = andConn.WriteMessage(websocket.BinaryMessage, andSdpBytes)

	// Wait for both local ICE connections (iOS <-> Global Server, Android <-> CN Server) to connect,
	// then pump bidirectional 20ms Opus RTP packets across the CN <-> Global :8443 mTLS trunk!
	stopPump := make(chan struct{})
	defer close(stopPump)
	go func() {
		var seq uint16 = 100
		var ts uint32 = 960
		tkr := time.NewTicker(20 * time.Millisecond)
		defer tkr.Stop()
		for {
			select {
			case <-stopPump:
				return
			case <-tkr.C:
				seq++
				ts += 960
				pkt := &rtp.Packet{
					Header: rtp.Header{
						Version:        2,
						PayloadType:    111,
						SequenceNumber: seq,
						Timestamp:      ts,
						SSRC:           0x11223344,
					},
					Payload: []byte{0xF8, 0xFF, 0xFE, 0x10, 0x20},
				}
				_ = iosTrack.WriteRTP(pkt)
				pkt2 := *pkt
				pkt2.SSRC = 0x55667788
				_ = andTrack.WriteRTP(&pkt2)
			}
		}
	}()

	select {
	case <-andRxCh:
	case <-time.After(5 * time.Second):
		t.Fatalf("timed out waiting for iOS@Global -> GlobalSrv -> mTLS Trunk -> CNSrv -> Android@CN Opus RTP")
	}
	select {
	case <-iosRxCh:
	case <-time.After(5 * time.Second):
		t.Fatalf("timed out waiting for Android@CN -> CNSrv -> mTLS Trunk -> GlobalSrv -> iOS@Global Opus RTP")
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
