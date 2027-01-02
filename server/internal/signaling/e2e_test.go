package signaling

import (
	"context"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cellbridge/server/internal/media"
	"github.com/cellbridge/server/internal/pb"
	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
	"github.com/cellbridge/server/internal/push"
	"github.com/cellbridge/server/internal/store"
	"github.com/gorilla/websocket"
)

func genP8(t *testing.T) []byte {
	t.Helper()
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(priv)
	if err != nil {
		t.Fatal(err)
	}
	return pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
}

func readEnv(t *testing.T, ws *websocket.Conn, format pb.WireFormat) *bridgev1.Envelope {
	t.Helper()
	return readEnvSkippingRTC(t, ws, format, "")
}

// ICE candidate counts depend on the host's interfaces. Give the whole wait
// one deadline and skip only this call's interleaved media negotiation. The
// caller must still see unexpected control frames, including other calls.
func readEnvSkippingRTC(t *testing.T, ws *websocket.Conn, format pb.WireFormat, callID string) *bridgev1.Envelope {
	t.Helper()
	deadline := time.Now().Add(4 * time.Second)
	if err := ws.SetReadDeadline(deadline); err != nil {
		t.Fatal(err)
	}
	for {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for control frame during call %q", callID)
		}
		_, raw, err := ws.ReadMessage()
		if err != nil {
			t.Fatalf("ws ReadMessage failed: %v", err)
		}
		env, err := pb.DecodeEnvelope(raw, format)
		if err != nil {
			t.Fatalf("DecodeEnvelope failed: %v", err)
		}
		if callID != "" && ((env.Type == "rtc.ice" && env.GetRtcIce().GetCallId() == callID) ||
			(env.Type == "rtc.sdp" && env.GetRtcSdp().GetCallId() == callID)) {
			continue
		}
		return env
	}
}

func writeEnv(t *testing.T, ws *websocket.Conn, env *bridgev1.Envelope, format pb.WireFormat) {
	t.Helper()
	raw, err := pb.EncodeEnvelope(env, format)
	if err != nil {
		t.Fatalf("EncodeEnvelope failed: %v", err)
	}
	msgType := websocket.BinaryMessage
	if format == pb.WireFormatJSON {
		msgType = websocket.TextMessage
	}
	if err := ws.WriteMessage(msgType, raw); err != nil {
		t.Fatalf("ws WriteMessage failed: %v", err)
	}
}

// The hub processes incoming envelopes in order on each WebSocket. A pong
// confirms registration and completion of all previous handlers on that socket.
func syncTestWebSocket(t *testing.T, ws *websocket.Conn, format pb.WireFormat) {
	t.Helper()
	now := time.Now().UnixMilli()
	writeEnv(t, ws, &bridgev1.Envelope{
		Type: "ping",
		Payload: &bridgev1.Envelope_Heartbeat{
			Heartbeat: &bridgev1.Heartbeat{ClientTimeMs: now},
		},
	}, format)
	if reply := readEnv(t, ws, format); reply.Type != "pong" || reply.GetHeartbeat().GetClientTimeMs() != now {
		t.Fatalf("expected matching pong, received %q", reply.Type)
	}
}

func TestEndToEndSignalingMTLSAndPushKitLifecycle(t *testing.T) {
	sec, err := GenerateSecurityBundle([]string{"127.0.0.1", "localhost"})
	if err != nil {
		t.Fatalf("GenerateSecurityBundle: %v", err)
	}

	var voipPushes atomic.Int32
	var smsPushes atomic.Int32
	apnsMock := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.Header.Get("apns-push-type") {
		case "voip":
			voipPushes.Add(1)
		case "alert":
			smsPushes.Add(1)
		}
		w.WriteHeader(http.StatusOK)
	}))
	apnsMock.EnableHTTP2 = true
	apnsMock.StartTLS()
	defer apnsMock.Close()

	apnsTLS := apnsMock.Client().Transport.(*http.Transport).TLSClientConfig.Clone()
	apnsTLS.NextProtos = []string{"h2"}
	aesKey, _ := base64.StdEncoding.DecodeString(sec.SMSAESKeyB64)

	pushSender, err := push.NewSender(push.Config{
		P8KeyPEM:         genP8(t),
		KeyID:            "K123456789",
		TeamID:           "T123456789",
		DefaultBundleID:  "com.cellbridge.ios",
		EndpointOverride: apnsMock.URL,
		TLSConfig:        apnsTLS,
		SMSAESKey:        aesKey,
	})
	if err != nil {
		t.Fatal(err)
	}

	st, err := store.Open(filepath.Join(t.TempDir(), "test.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	turnSrv, err := media.StartEmbeddedTURN(media.TURNConfig{
		ListenAddr: "127.0.0.1:0",
		PublicIP:   "127.0.0.1",
		HMACSecret: "test-hmac-secret",
		MinPort:    52000,
		MaxPort:    52040,
	})
	if err != nil {
		t.Fatal(err)
	}
	defer turnSrv.Close()

	var hub *Hub
	mediaMgr, err := media.NewBridgeManager(media.BridgeManagerConfig{
		OnLocalICE: func(callID string, leg media.Leg, ice *bridgev1.RtcIce) {
			if hub != nil {
				hub.HandleLocalICE(callID, leg, ice)
			}
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer mediaMgr.CloseAll()

	iosPubBytes, _ := base64.StdEncoding.DecodeString(sec.IOSPublicKeyB64)
	hub = NewHub(HubConfig{
		Auth: AuthConfig{
			RequireAndroidMTLS: true,
			IOSPublicKey:       ed25519.PublicKey(iosPubBytes),
		},
		Store:          st,
		Media:          mediaMgr,
		TURN:           turnSrv,
		Push:           pushSender,
		ParkingTimeout: 5 * time.Second,
	})

	srvTLS, err := BuildServerTLSConfig(sec.ServerCertPEM, sec.ServerKeyPEM, sec.CAPEM, false)
	if err != nil {
		t.Fatal(err)
	}

	mux := http.NewServeMux()
	mux.HandleFunc("/ws", hub.ServeWS)
	ts := httptest.NewUnstartedServer(mux)
	ts.TLS = srvTLS
	ts.StartTLS()
	defer ts.Close()

	wssURL := "wss" + strings.TrimPrefix(ts.URL, "https") + "/ws"

	caPool := x509.NewCertPool()
	caPool.AppendCertsFromPEM(sec.CAPEM)

	// 1. Connect iOS using Ed25519 JWT (JSON wire format) and register PushKit + APNs tokens
	iosDialer := websocket.Dialer{
		TLSClientConfig: &tls.Config{
			RootCAs:    caPool,
			MinVersion: tls.VersionTLS13,
		},
	}
	iosHdr := http.Header{}
	iosHdr.Set("Authorization", "Bearer "+sec.IOSJWT)
	iosWS, _, err := iosDialer.Dial(wssURL+"?role=ios&format=json&device_id=iphone16", iosHdr)
	if err != nil {
		t.Fatalf("iOS WSS dial failed: %v", err)
	}

	initSnap := readEnv(t, iosWS, pb.WireFormatJSON)
	if initSnap.Type != "sync.snapshot" || initSnap.GetSyncSnapshot().GetTurnCredentials() == nil {
		t.Fatalf("expected initial sync.snapshot with TURN credentials, got %+v", initSnap)
	}

	writeEnv(t, iosWS, &bridgev1.Envelope{
		Seq:  1,
		Type: "push.register",
		Payload: &bridgev1.Envelope_PushTokenRegister{
			PushTokenRegister: &bridgev1.PushTokenRegister{
				VoipPushToken:  "1122334455667788",
				AlertPushToken: "8877665544332211",
				BundleId:       "com.cellbridge.ios",
				CallUiMode:     "live_communication_kit",
			},
		},
	}, pb.WireFormatJSON)

	// Queue an outbound SMS from iOS BEFORE Android connects -> verifies offline outbound queue!
	writeEnv(t, iosWS, &bridgev1.Envelope{
		Seq:  2,
		Type: "sms.outbound",
		Payload: &bridgev1.Envelope_SmsOutbound{
			SmsOutbound: &bridgev1.SmsOutbound{
				MsgId:     "out-sms-001",
				SubId:     1,
				Recipient: "10086",
				Body:      "CXLL",
			},
		},
	}, pb.WireFormatJSON)

	syncTestWebSocket(t, iosWS, pb.WireFormatJSON)
	// Disconnect iOS to simulate locked/killed background state!
	_ = iosWS.Close()
	waitFor(t, "iOS disconnect", func() bool { return hub.RuntimeStatus()["ios_peers"] == 0 })

	// 2. Connect OnePlus 11 (PHB110) using mTLS client certificate (binary Protobuf wire format)
	androidCert, err := tls.X509KeyPair(sec.AndroidCertPEM, sec.AndroidKeyPEM)
	if err != nil {
		t.Fatal(err)
	}
	androidDialer := websocket.Dialer{
		TLSClientConfig: &tls.Config{
			RootCAs:      caPool,
			Certificates: []tls.Certificate{androidCert},
			MinVersion:   tls.VersionTLS13,
		},
	}
	andWS, _, err := androidDialer.Dial(wssURL+"?role=android&device_id=phb110", nil)
	if err != nil {
		t.Fatalf("Android mTLS WSS dial failed: %v", err)
	}
	defer andWS.Close()

	// Android receives TURN credentials AND the queued outbound SMS!
	andMsg1 := readEnv(t, andWS, pb.WireFormatProtobuf)
	andMsg2 := readEnv(t, andWS, pb.WireFormatProtobuf)
	if andMsg1.Type != "turn.credentials" || andMsg2.Type != "sms.outbound" || andMsg2.GetSmsOutbound().GetBody() != "CXLL" {
		t.Fatalf("unexpected initial Android messages: %s, %s", andMsg1.Type, andMsg2.Type)
	}

	// 3. Android sends inbound OTP SMS twice within 5s window -> Server deduplicates & sends only 1 APNs push!
	nowMs := time.Now().UnixMilli()
	otpSMS := &bridgev1.SmsInbound{
		MsgId:       "in-sms-otp-1",
		SubId:       2,
		SlotIndex:   1,
		SimLabel:    "SIM2 联通",
		Sender:      "10690000",
		Body:        "您的登录验证码为 639104，5分钟内有效。",
		TimestampMs: nowMs,
	}
	writeEnv(t, andWS, &bridgev1.Envelope{
		Seq:     1,
		Type:    "sms.inbound",
		Payload: &bridgev1.Envelope_SmsInbound{SmsInbound: otpSMS},
	}, pb.WireFormatProtobuf)
	_ = readEnv(t, andWS, pb.WireFormatProtobuf) // sms.ack

	// Duplicate from ContentObserver 300ms later with different UUID -> still deduplicated!
	dupSMS := &bridgev1.SmsInbound{
		MsgId:       "in-sms-otp-dup",
		SubId:       2,
		SlotIndex:   1,
		SimLabel:    "SIM2 联通",
		Sender:      "10690000",
		Body:        "您的登录验证码为 639104，5分钟内有效。",
		TimestampMs: nowMs + 300,
	}
	writeEnv(t, andWS, &bridgev1.Envelope{
		Seq:     2,
		Type:    "sms.inbound",
		Payload: &bridgev1.Envelope_SmsInbound{SmsInbound: dupSMS},
	}, pb.WireFormatProtobuf)
	_ = readEnv(t, andWS, pb.WireFormatProtobuf) // sms.ack

	// Wait for dispatch before waiting for the asynchronous APNs requests.
	syncTestWebSocket(t, andWS, pb.WireFormatProtobuf)
	hub.pushWG.Wait()
	if smsPushes.Load() != 1 {
		t.Fatalf("expected exactly 1 deduplicated APNs SMS push, got %d", smsPushes.Load())
	}

	// 4. Test Early Caller Cancel BEFORE iOS Wakes Up (PushKit Iron Law Verification!)
	writeEnv(t, andWS, &bridgev1.Envelope{
		Seq:  3,
		Type: "call.inbound_ringing",
		Payload: &bridgev1.Envelope_CallInboundRinging{
			CallInboundRinging: &bridgev1.CallInboundRinging{
				CallId:       "call-early-cancel",
				SubId:        1,
				SlotIndex:    0,
				CallerNumber: "+8613912345678",
				SimLabel:     "SIM1 移动",
			},
		},
	}, pb.WireFormatProtobuf)

	syncTestWebSocket(t, andWS, pb.WireFormatProtobuf)
	hub.pushWG.Wait()
	if voipPushes.Load() != 1 {
		t.Fatalf("expected 1 VoIP PushKit wakeup, got %d", voipPushes.Load())
	}

	// Caller hangs up BEFORE iPhone WebSocket reconnects!
	writeEnv(t, andWS, &bridgev1.Envelope{
		Seq:  4,
		Type: "call.hangup",
		Payload: &bridgev1.Envelope_CallHangup{
			CallHangup: &bridgev1.CallHangup{
				CallId: "call-early-cancel",
				Reason: bridgev1.HangupReason_HANGUP_REASON_REMOTE_CANCEL,
			},
		},
	}, pb.WireFormatProtobuf)

	syncTestWebSocket(t, andWS, pb.WireFormatProtobuf)
	hub.pushWG.Wait()
	// MUST STILL BE 1 VoIP PUSH (NEVER send a 2nd VoIP push to cancel)!
	if voipPushes.Load() != 1 {
		t.Fatalf("PushKit Iron Law violated! VoIP push count became %d", voipPushes.Load())
	}

	// Now iOS wakes up from PushKit and connects WebSocket -> receives unread SMS in snapshot + immediate REMOTE_CANCEL!
	iosWS2, _, err := iosDialer.Dial(wssURL+"?role=ios&format=json&device_id=iphone16", iosHdr)
	if err != nil {
		t.Fatalf("iOS reconnect failed: %v", err)
	}
	defer iosWS2.Close()

	snap2 := readEnv(t, iosWS2, pb.WireFormatJSON)
	if snap2.Type != "sync.snapshot" || len(snap2.GetSyncSnapshot().GetUnreadSms()) != 1 {
		t.Fatalf("expected 1 unread SMS in catch-up snapshot, got %+v", snap2)
	}

	cancelFrame := readEnv(t, iosWS2, pb.WireFormatJSON)
	if cancelFrame.Type != "call.hangup" ||
		cancelFrame.GetCallHangup().GetReason() != bridgev1.HangupReason_HANGUP_REASON_REMOTE_CANCEL {
		t.Fatalf("expected immediate call.hangup(REMOTE_CANCEL) upon PushKit WS wakeup, got %+v", cancelFrame)
	}

	// 5. Security check: Android mTLS client certificate MUST NOT be allowed to spoof ?role=ios
	_, spoofResp, spoofErr := androidDialer.Dial(wssURL+"?role=ios&format=json", nil)
	if spoofErr == nil || spoofResp == nil || spoofResp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected Android mTLS cert spoofing role=ios to fail with 401, err=%v resp=%v", spoofErr, spoofResp)
	}

	// 6. Full Outbound Dial + Alerting + Active + DTMF + Late Zombie SDP Guard
	const outboundID = "call-out-10086"
	writeEnv(t, iosWS2, &bridgev1.Envelope{
		Seq:  10,
		Type: "call.dial",
		Payload: &bridgev1.Envelope_CallDial{
			CallDial: &bridgev1.CallDial{
				CallId:       outboundID,
				SubId:        1,
				CalleeNumber: "10086",
				SdpOffer:     dialTestOffer(t),
			},
		},
	}, pb.WireFormatJSON)

	dialOnAnd := readEnvSkippingRTC(t, andWS, pb.WireFormatProtobuf, outboundID)
	if dialOnAnd.Type != "call.dial" || dialOnAnd.GetCallDial().GetCallId() != outboundID ||
		dialOnAnd.GetCallDial().GetCalleeNumber() != "10086" ||
		!strings.Contains(dialOnAnd.GetCallDial().GetSdpOffer(), "a=candidate:") {
		t.Fatalf("expected call.dial on Android with embedded ICE candidates in SDP offer, got %+v", dialOnAnd)
	}

	// Android reports ACTIVE
	writeEnv(t, andWS, &bridgev1.Envelope{
		Seq:  11,
		Type: "call.state_changed",
		Payload: &bridgev1.Envelope_CallStateChanged{
			CallStateChanged: &bridgev1.CallStateChanged{
				CallId:    outboundID,
				State:     bridgev1.CallState_CALL_STATE_ACTIVE,
				SlotIndex: 0,
				SimLabel:  "SIM1 移动",
			},
		},
	}, pb.WireFormatProtobuf)

	activeOnIOS := readEnvSkippingRTC(t, iosWS2, pb.WireFormatJSON, outboundID)
	if activeOnIOS.Type != "call.state_changed" || activeOnIOS.GetCallStateChanged().GetCallId() != outboundID ||
		activeOnIOS.GetCallStateChanged().GetState() != bridgev1.CallState_CALL_STATE_ACTIVE {
		t.Fatalf("expected call.state_changed(ACTIVE) on iOS, got %+v", activeOnIOS)
	}

	// iOS sends DTMF "1" -> Android receives call.dtmf
	writeEnv(t, iosWS2, &bridgev1.Envelope{
		Seq:  12,
		Type: "call.dtmf",
		Payload: &bridgev1.Envelope_CallDtmf{
			CallDtmf: &bridgev1.CallDtmf{
				CallId:     outboundID,
				Digit:      "1",
				DurationMs: 160,
			},
		},
	}, pb.WireFormatJSON)
	dtmfOnAnd := readEnvSkippingRTC(t, andWS, pb.WireFormatProtobuf, outboundID)
	if dtmfOnAnd.Type != "call.dtmf" || dtmfOnAnd.GetCallDtmf().GetCallId() != outboundID ||
		dtmfOnAnd.GetCallDtmf().GetDigit() != "1" {
		t.Fatalf("expected call.dtmf('1') on Android, got %+v", dtmfOnAnd)
	}

	// Bidirectional Call Hold (iOS -> Android HOLDING, then resuming ACTIVE) + RuntimeStatus check
	writeEnv(t, iosWS2, &bridgev1.Envelope{
		Seq:  13,
		Type: "call.hold",
		Payload: &bridgev1.Envelope_CallHold{
			CallHold: &bridgev1.CallHold{
				CallId: outboundID,
				OnHold: true,
			},
		},
	}, pb.WireFormatJSON)
	holdOnAnd := readEnvSkippingRTC(t, andWS, pb.WireFormatProtobuf, outboundID)
	if holdOnAnd.Type != "call.hold" || holdOnAnd.GetCallHold().GetCallId() != outboundID ||
		!holdOnAnd.GetCallHold().GetOnHold() {
		t.Fatalf("expected call.hold(on_hold=true) on Android, got %+v", holdOnAnd)
	}
	rtStatus := hub.RuntimeStatus()
	if rtStatus["android_online"] != true || rtStatus["ios_peers"] != 1 || rtStatus["active_calls"] != 1 {
		t.Fatalf("unexpected hub.RuntimeStatus() while on hold: %+v", rtStatus)
	}

	// Verify Call-Waiting / Busy Glare Protection:
	// (a) Concurrent 2nd outbound dial from iOS gets immediate USER_BUSY without disturbing call-out-10086
	writeEnv(t, iosWS2, &bridgev1.Envelope{
		Seq:  14,
		Type: "call.dial",
		Payload: &bridgev1.Envelope_CallDial{
			CallDial: &bridgev1.CallDial{
				CallId:       "call-out-second-busy",
				SubId:        1,
				CalleeNumber: "10010",
			},
		},
	}, pb.WireFormatJSON)
	busyDialReply := readEnvSkippingRTC(t, iosWS2, pb.WireFormatJSON, outboundID)
	if busyDialReply.Type != "call.hangup" ||
		busyDialReply.GetCallHangup().GetCallId() != "call-out-second-busy" ||
		busyDialReply.GetCallHangup().GetReason() != bridgev1.HangupReason_HANGUP_REASON_USER_BUSY {
		t.Fatalf("expected immediate call.hangup(USER_BUSY) for concurrent 2nd dial, got %+v", busyDialReply)
	}

	// (b) Concurrent 2nd inbound call on Android gets call.reject(USER_BUSY) + iOS system.alert (and ZERO extra VoIP push!)
	voipBeforeBusy := voipPushes.Load()
	writeEnv(t, andWS, &bridgev1.Envelope{
		Seq:  15,
		Type: "call.inbound_ringing",
		Payload: &bridgev1.Envelope_CallInboundRinging{
			CallInboundRinging: &bridgev1.CallInboundRinging{
				CallId:       "call-in-second-busy",
				SubId:        2,
				SlotIndex:    1,
				CallerNumber: "+8613700009999",
				SimLabel:     "SIM2 联通",
			},
		},
	}, pb.WireFormatProtobuf)
	busyAndReply := readEnvSkippingRTC(t, andWS, pb.WireFormatProtobuf, outboundID)
	if busyAndReply.Type != "call.reject" ||
		busyAndReply.GetCallReject().GetCallId() != "call-in-second-busy" ||
		busyAndReply.GetCallReject().GetReason() != bridgev1.HangupReason_HANGUP_REASON_USER_BUSY {
		t.Fatalf("expected call.reject(USER_BUSY) on Android for 2nd incoming call, got %+v", busyAndReply)
	}
	busyAlertOnIOS := readEnvSkippingRTC(t, iosWS2, pb.WireFormatJSON, outboundID)
	if busyAlertOnIOS.Type != "system.alert" {
		t.Fatalf("expected non-disruptive system.alert on iOS for rejected 2nd incoming call, got %+v", busyAlertOnIOS)
	}
	syncTestWebSocket(t, andWS, pb.WireFormatProtobuf)
	hub.pushWG.Wait()
	if voipPushes.Load() != voipBeforeBusy {
		t.Fatalf("expected ZERO VoIP push for busy 2nd call, got delta %d", voipPushes.Load()-voipBeforeBusy)
	}

	// Hangup outbound call, then send late rtc.sdp -> verify NO zombie BridgeSession is resurrected!
	writeEnv(t, iosWS2, &bridgev1.Envelope{
		Seq:  16,
		Type: "call.hangup",
		Payload: &bridgev1.Envelope_CallHangup{
			CallHangup: &bridgev1.CallHangup{
				CallId: outboundID,
				Reason: bridgev1.HangupReason_HANGUP_REASON_IOS_HANGUP,
			},
		},
	}, pb.WireFormatJSON)
	hangupOnAnd := readEnvSkippingRTC(t, andWS, pb.WireFormatProtobuf, outboundID)
	if hangupOnAnd.Type != "call.hangup" || hangupOnAnd.GetCallHangup().GetCallId() != outboundID {
		t.Fatalf("expected call.hangup on Android for %q, got %+v", outboundID, hangupOnAnd)
	}

	writeEnv(t, iosWS2, &bridgev1.Envelope{
		Seq:  17,
		Type: "rtc.sdp",
		Payload: &bridgev1.Envelope_RtcSdp{
			RtcSdp: &bridgev1.RtcSdp{
				CallId:  outboundID,
				SdpType: bridgev1.SdpType_SDP_TYPE_OFFER,
				Sdp:     "v=0\r\n",
			},
		},
	}, pb.WireFormatJSON)
	syncTestWebSocket(t, iosWS2, pb.WireFormatJSON)
	if _, leaked := mediaMgr.GetSession(outboundID); leaked {
		t.Fatalf("zombie BridgeSession leaked after call.hangup on late rtc.sdp!")
	}
	hub.Close()
}

func TestAndroidOfflineGraceWindowAndDynamicTLSReload(t *testing.T) {
	// Part 1: Verify zero-downtime TLS leaf certificate hot-reload when cert/key files rotate on disk
	dir := t.TempDir()
	sec1, err := GenerateSecurityBundle([]string{"127.0.0.1", "localhost"})
	if err != nil {
		t.Fatal(err)
	}
	sec2, err := GenerateSecurityBundle([]string{"127.0.0.1", "localhost"})
	if err != nil {
		t.Fatal(err)
	}

	certPath := filepath.Join(dir, "server.crt")
	keyPath := filepath.Join(dir, "server.key")
	if err := os.WriteFile(certPath, sec1.ServerCertPEM, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(keyPath, sec1.ServerKeyPEM, 0o600); err != nil {
		t.Fatal(err)
	}

	dynTLS, err := BuildDynamicServerTLSConfig(certPath, keyPath, "", false)
	if err != nil {
		t.Fatal(err)
	}
	c1, err := dynTLS.GetCertificate(&tls.ClientHelloInfo{})
	if err != nil || c1 == nil {
		t.Fatalf("initial GetCertificate failed: %v", err)
	}
	leaf1, _ := x509.ParseCertificate(c1.Certificate[0])

	// Rotate certificate on disk with updated mtime
	if err := os.WriteFile(certPath, sec2.ServerCertPEM, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(keyPath, sec2.ServerKeyPEM, 0o600); err != nil {
		t.Fatal(err)
	}
	future := time.Now().Add(5 * time.Second)
	_ = os.Chtimes(certPath, future, future)
	_ = os.Chtimes(keyPath, future, future)

	c2, err := dynTLS.GetCertificate(&tls.ClientHelloInfo{})
	if err != nil || c2 == nil {
		t.Fatalf("reloaded GetCertificate failed: %v", err)
	}
	leaf2, _ := x509.ParseCertificate(c2.Certificate[0])
	if string(leaf1.Raw) == string(leaf2.Raw) {
		t.Fatalf("expected BuildDynamicServerTLSConfig to hot-reload rotated certificate")
	}

	// Part 2: Verify ACTIVE call survives brief Android WS blip, then cleans up after AndroidOfflineGrace expires
	iosPubBytes, _ := base64.StdEncoding.DecodeString(sec1.IOSPublicKeyB64)
	hub := NewHub(HubConfig{
		Auth: AuthConfig{
			AndroidSharedToken: "psk-and",
			IOSPublicKey:       ed25519.PublicKey(iosPubBytes),
		},
		AndroidOfflineGrace: 180 * time.Millisecond,
	})
	defer hub.Close()

	mux := http.NewServeMux()
	mux.HandleFunc("/ws", hub.ServeWS)
	srv := httptest.NewServer(mux)
	defer srv.Close()
	wsURL := "ws" + strings.TrimPrefix(srv.URL, "http") + "/ws"

	andHdr := http.Header{"Authorization": []string{"Bearer psk-and"}}
	andWS, _, err := websocket.DefaultDialer.Dial(wsURL+"?role=android&device_id=pixel-8", andHdr)
	if err != nil {
		t.Fatal(err)
	}
	// Upgrade can return to the client before the server registers Android.
	syncTestWebSocket(t, andWS, pb.WireFormatProtobuf)
	iosHdr := http.Header{"Authorization": []string{"Bearer " + sec1.IOSJWT}}
	iosWS, _, err := websocket.DefaultDialer.Dial(wsURL+"?role=ios&format=json&device_id=iphone16", iosHdr)
	if err != nil {
		t.Fatal(err)
	}
	defer iosWS.Close()
	if !readEnv(t, iosWS, pb.WireFormatJSON).GetSyncSnapshot().GetAndroidOnline() {
		t.Fatal("Android must be online before the outbound dial")
	}

	// Place outbound call and transition to ACTIVE
	writeEnv(t, iosWS, &bridgev1.Envelope{
		Seq:  1,
		Type: "call.dial",
		Payload: &bridgev1.Envelope_CallDial{
			CallDial: &bridgev1.CallDial{CallId: "call-grace-1", SubId: 1, CalleeNumber: "10086"},
		},
	}, pb.WireFormatJSON)
	if readEnv(t, andWS, pb.WireFormatProtobuf).GetCallDial().GetCallId() != "call-grace-1" {
		t.Fatal("Android did not receive the outbound dial")
	}

	writeEnv(t, andWS, &bridgev1.Envelope{
		Seq:  1,
		Type: "call.state_changed",
		Payload: &bridgev1.Envelope_CallStateChanged{
			CallStateChanged: &bridgev1.CallStateChanged{
				CallId: "call-grace-1",
				State:  bridgev1.CallState_CALL_STATE_ACTIVE,
			},
		},
	}, pb.WireFormatProtobuf)
	if readEnv(t, iosWS, pb.WireFormatJSON).GetCallStateChanged().GetState() != bridgev1.CallState_CALL_STATE_ACTIVE {
		t.Fatal("expected an active call before the Android disconnect")
	}

	// Simulate transient Android Wi-Fi drop for 40ms (< 180ms grace) followed by reconnect!
	_ = andWS.Close()
	_ = readEnv(t, iosWS, pb.WireFormatJSON) // offline system.alert
	time.Sleep(40 * time.Millisecond)
	if hub.RuntimeStatus()["active_calls"] != 1 {
		t.Fatalf("expected ACTIVE call to survive 40ms transient Android WS blip!")
	}
	andWS2, _, err := websocket.DefaultDialer.Dial(wsURL+"?role=android&device_id=pixel-8", andHdr)
	if err != nil {
		t.Fatal(err)
	}
	syncTestWebSocket(t, andWS2, pb.WireFormatProtobuf)
	time.Sleep(220 * time.Millisecond)
	// Because Android reconnected within grace window, call MUST STILL BE ALIVE!
	if hub.RuntimeStatus()["active_calls"] != 1 {
		t.Fatalf("expected reconnected Android to cancel offline grace timer; active_calls=%v", hub.RuntimeStatus()["active_calls"])
	}

	// Now disconnect Android permanently -> after 180ms grace window, orphaned call cleans up & notifies iOS!
	_ = andWS2.Close()
	_ = readEnv(t, iosWS, pb.WireFormatJSON) // offline system.alert
	hangupOnIOS := readEnv(t, iosWS, pb.WireFormatJSON)
	if hangupOnIOS.Type != "call.hangup" ||
		hangupOnIOS.GetCallHangup().GetReason() != bridgev1.HangupReason_HANGUP_REASON_NO_CARRIER {
		t.Fatalf("expected call.hangup(NO_CARRIER) on iOS after grace timeout, got %+v", hangupOnIOS)
	}
	if hub.RuntimeStatus()["active_calls"] != 0 {
		t.Fatalf("expected 0 active_calls after grace cleanup, got %v", hub.RuntimeStatus()["active_calls"])
	}
}

func TestOTAPKIEnrollmentForAndroidAndIOS(t *testing.T) {
	ctx := context.Background()
	st, err := store.Open(filepath.Join(t.TempDir(), "enroll.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	bundle, err := GenerateSecurityBundle([]string{"127.0.0.1", "localhost"})
	if err != nil {
		t.Fatal(err)
	}
	iosPrivBytes, _ := base64.StdEncoding.DecodeString(bundle.IOSPrivateKeyB64)
	iosPubBytes, _ := base64.StdEncoding.DecodeString(bundle.IOSPublicKeyB64)

	hub := NewHub(HubConfig{
		Store: st,
		Auth: AuthConfig{
			RequireAndroidMTLS: true,
			IOSPublicKey:       ed25519.PublicKey(iosPubBytes),
		},
	})
	defer hub.Close()

	code, err := GenerateEnrollmentCode()
	if err != nil {
		t.Fatal(err)
	}
	if err := st.CreateEnrollmentToken(ctx, code, "unit-test", 1*time.Hour); err != nil {
		t.Fatal(err)
	}

	mux := http.NewServeMux()
	mux.HandleFunc("/ws", hub.ServeWS)
	mux.HandleFunc("/api/v1/enroll", NewEnrollHandler(EnrollConfig{
		Store:         st,
		CAPEM:         bundle.CAPEM,
		CAKeyPEM:      bundle.CAKeyPEM,
		IOSPrivateKey: ed25519.PrivateKey(iosPrivBytes),
		SMSAESKeyB64:  bundle.SMSAESKeyB64,
	}))

	serverTLS, err := BuildServerTLSConfig(bundle.ServerCertPEM, bundle.ServerKeyPEM, bundle.CAPEM, false)
	if err != nil {
		t.Fatal(err)
	}
	srv := httptest.NewUnstartedServer(mux)
	srv.TLS = serverTLS
	srv.StartTLS()
	defer srv.Close()

	caPool := x509.NewCertPool()
	caPool.AppendCertsFromPEM(bundle.CAPEM)
	enrollHTTP := &http.Client{
		Transport: &http.Transport{
			TLSClientConfig: &tls.Config{RootCAs: caPool, MinVersion: tls.VersionTLS13},
		},
	}

	// 1. Enroll Android Gateway ("xiaomi-14") -> receives dynamically minted ECDSA P-256 mTLS client cert!
	andReq := `{"code":"` + code + `","role":"android","device_id":"xiaomi-14"}`
	resp1, err := enrollHTTP.Post(srv.URL+"/api/v1/enroll", "application/json", strings.NewReader(andReq))
	if err != nil {
		t.Fatal(err)
	}
	defer resp1.Body.Close()
	if resp1.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 OK for Android enrollment, got %d", resp1.StatusCode)
	}
	var andBundle map[string]string
	if err := json.NewDecoder(resp1.Body).Decode(&andBundle); err != nil {
		t.Fatal(err)
	}
	mintedPair, err := tls.X509KeyPair([]byte(andBundle["client_cert_pem"]), []byte(andBundle["client_key_pem"]))
	if err != nil {
		t.Fatalf("parse minted Android mTLS cert/key: %v", err)
	}
	parsedLeaf, _ := x509.ParseCertificate(mintedPair.Certificate[0])
	if parsedLeaf.Subject.CommonName != "android-xiaomi-14" {
		t.Fatalf("expected dedicated CN=android-xiaomi-14, got %s", parsedLeaf.Subject.CommonName)
	}

	// Connect Android to mTLS-enforced /ws using the freshly minted client certificate!
	andDialer := websocket.Dialer{
		TLSClientConfig: &tls.Config{
			RootCAs:      caPool,
			Certificates: []tls.Certificate{mintedPair},
			MinVersion:   tls.VersionTLS13,
		},
	}
	andWS, _, err := andDialer.Dial(andBundle["ws_url"], nil)
	if err != nil {
		t.Fatalf("Android mTLS WebSocket connect with minted cert failed: %v", err)
	}
	defer andWS.Close()

	// 2. Enroll iOS App Store Client ("iphone-16-pro") using the SAME pairing code -> succeeds once for role=ios!
	iosReq := `{"code":"` + code + `","role":"ios","device_id":"iphone-16-pro"}`
	resp2, err := enrollHTTP.Post(srv.URL+"/api/v1/enroll", "application/json", strings.NewReader(iosReq))
	if err != nil {
		t.Fatal(err)
	}
	defer resp2.Body.Close()
	if resp2.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 OK for iOS enrollment, got %d", resp2.StatusCode)
	}
	var iosBundle map[string]string
	if err := json.NewDecoder(resp2.Body).Decode(&iosBundle); err != nil {
		t.Fatal(err)
	}
	if iosBundle["sms_aes_b64"] != bundle.SMSAESKeyB64 {
		t.Fatalf("expected matching E2EE AES key in iOS enrollment bundle")
	}

	// Connect iOS to /ws using the minted Ed25519 JWT and pinned Root CA!
	iosDialer := websocket.Dialer{
		TLSClientConfig: &tls.Config{RootCAs: caPool, MinVersion: tls.VersionTLS13},
	}
	iosWS, _, err := iosDialer.Dial(iosBundle["wss_url"], http.Header{
		"Authorization": []string{"Bearer " + iosBundle["ios_jwt"]},
	})
	if err != nil {
		t.Fatalf("iOS WebSocket connect with enrolled JWT failed: %v", err)
	}
	defer iosWS.Close()
	snap := readEnv(t, iosWS, pb.WireFormatJSON)
	if snap.Type != "sync.snapshot" || !snap.GetSyncSnapshot().GetAndroidOnline() {
		t.Fatalf("expected sync.snapshot with Android online=true, got %+v", snap)
	}

	// 3. Replay attempt of the redeemed code MUST fail with 401 Unauthorized for both Android and iOS!
	replay1, err := enrollHTTP.Post(srv.URL+"/api/v1/enroll", "application/json", strings.NewReader(andReq))
	if err != nil {
		t.Fatal(err)
	}
	replay1.Body.Close()
	if replay1.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 Unauthorized on Android replay, got %d", replay1.StatusCode)
	}

	replay2, err := enrollHTTP.Post(srv.URL+"/api/v1/enroll", "application/json", strings.NewReader(iosReq))
	if err != nil {
		t.Fatal(err)
	}
	replay2.Body.Close()
	if replay2.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 Unauthorized on iOS replay, got %d", replay2.StatusCode)
	}
}

func TestDeviceRevocationZombieSupersessionMultiIOSAndLANHostInference(t *testing.T) {
	// 1. Verify ResolveEnrollWSHost overrides default loopback 127.0.0.1:8443 when client arrives on LAN/WAN IP
	if got := ResolveEnrollWSHost("127.0.0.1:8443", "192.168.50.8:8443"); got != "192.168.50.8:8443" {
		t.Fatalf("expected LAN host 192.168.50.8:8443 to override loopback default, got %q", got)
	}
	if got := ResolveEnrollWSHost("bridge.example.com:8443", "192.168.50.8:8443"); got != "bridge.example.com:8443" {
		t.Fatalf("expected explicit non-loopback PublicWSHost to take precedence, got %q", got)
	}

	ctx := context.Background()
	st, err := store.Open(filepath.Join(t.TempDir(), "revocation.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	bundle, err := GenerateSecurityBundle([]string{"127.0.0.1", "localhost"})
	if err != nil {
		t.Fatal(err)
	}
	iosPrivBytes, _ := base64.StdEncoding.DecodeString(bundle.IOSPrivateKeyB64)
	iosPubBytes, _ := base64.StdEncoding.DecodeString(bundle.IOSPublicKeyB64)
	aesKey, _ := base64.StdEncoding.DecodeString(bundle.SMSAESKeyB64)

	// Set up mock APNs HTTP/2 server to verify multi-iOS VoIP push & offline missed-call alert!
	var apnsPushCount atomic.Int32
	apnsSrv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		apnsPushCount.Add(1)
		w.WriteHeader(http.StatusOK)
	}))
	apnsSrv.EnableHTTP2 = true
	apnsSrv.StartTLS()
	defer apnsSrv.Close()
	apnsTLS := apnsSrv.Client().Transport.(*http.Transport).TLSClientConfig.Clone()
	apnsTLS.NextProtos = []string{"h2"}

	pushSender, err := push.NewSender(push.Config{
		P8KeyPEM:         genP8(t),
		KeyID:            "KEY1234567",
		TeamID:           "TEAM123456",
		DefaultBundleID:  "com.cellbridge.ios",
		EndpointOverride: apnsSrv.URL,
		TLSConfig:        apnsTLS,
		SMSAESKey:        aesKey,
	})
	if err != nil {
		t.Fatal(err)
	}

	turnSrv, err := media.StartEmbeddedTURN(media.TURNConfig{
		ListenAddr: "127.0.0.1:0",
		PublicIP:   "127.0.0.1",
		HMACSecret: "turn-secret-rot",
		MinPort:    52100,
		MaxPort:    52120,
	})
	if err != nil {
		t.Fatal(err)
	}
	defer turnSrv.Close()

	hub := NewHub(HubConfig{
		Store: st,
		TURN:  turnSrv,
		Push:  pushSender,
		Auth: AuthConfig{
			RequireAndroidMTLS: true,
			IOSPublicKey:       ed25519.PublicKey(iosPubBytes),
		},
		TurnRefreshInterval: 1 * time.Hour,
	})
	defer hub.Close()

	code1, _ := GenerateEnrollmentCode()
	_ = st.CreateEnrollmentToken(ctx, code1, "pair-1", 1*time.Hour)
	code2, _ := GenerateEnrollmentCode()
	_ = st.CreateEnrollmentToken(ctx, code2, "pair-2", 1*time.Hour)

	mux := http.NewServeMux()
	mux.HandleFunc("/ws", hub.ServeWS)
	mux.HandleFunc("/api/v1/enroll", NewEnrollHandler(EnrollConfig{
		Store:         st,
		PublicWSHost:  "127.0.0.1:8443", // Loopback default should yield to srv's real port!
		CAPEM:         bundle.CAPEM,
		CAKeyPEM:      bundle.CAKeyPEM,
		IOSPrivateKey: ed25519.PrivateKey(iosPrivBytes),
		SMSAESKeyB64:  bundle.SMSAESKeyB64,
	}))

	serverTLS, err := BuildServerTLSConfig(bundle.ServerCertPEM, bundle.ServerKeyPEM, bundle.CAPEM, false)
	if err != nil {
		t.Fatal(err)
	}
	srv := httptest.NewUnstartedServer(mux)
	srv.TLS = serverTLS
	srv.StartTLS()
	defer srv.Close()

	caPool := x509.NewCertPool()
	caPool.AppendCertsFromPEM(bundle.CAPEM)
	enrollHTTP := &http.Client{
		Transport: &http.Transport{
			TLSClientConfig: &tls.Config{RootCAs: caPool, MinVersion: tls.VersionTLS13},
		},
	}

	// Enroll Android + two iPhones (iphone-a and iphone-b)
	enroll := func(code, role, devID string) map[string]string {
		t.Helper()
		body := `{"code":"` + code + `","role":"` + role + `","device_id":"` + devID + `"}`
		resp, err := enrollHTTP.Post(srv.URL+"/api/v1/enroll", "application/json", strings.NewReader(body))
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("enroll(%s,%s) status=%d", role, devID, resp.StatusCode)
		}
		var out map[string]string
		_ = json.NewDecoder(resp.Body).Decode(&out)
		return out
	}

	andCreds := enroll(code1, "android", "pixel-9")
	iosACreds := enroll(code1, "ios", "iphone-a")
	iosBCreds := enroll(code2, "ios", "iphone-b")

	// Connect Android #1, then supersede with Android #2 (same device_id=pixel-9) -> zombie socket #1 evicted in 0ms!
	andPair, _ := tls.X509KeyPair([]byte(andCreds["client_cert_pem"]), []byte(andCreds["client_key_pem"]))
	andDialer := websocket.Dialer{
		TLSClientConfig: &tls.Config{
			RootCAs:      caPool,
			Certificates: []tls.Certificate{andPair},
			MinVersion:   tls.VersionTLS13,
		},
	}
	wsHostURL := "wss" + strings.TrimPrefix(srv.URL, "https") + "/ws"
	andWS1, _, err := andDialer.Dial(wsHostURL+"?role=android&device_id=pixel-9", nil)
	if err != nil {
		t.Fatal(err)
	}
	_ = readEnv(t, andWS1, pb.WireFormatProtobuf) // initial turn.credentials

	andWS2, _, err := andDialer.Dial(wsHostURL+"?role=android&device_id=pixel-9", nil)
	if err != nil {
		t.Fatal(err)
	}
	defer andWS2.Close()
	_ = readEnv(t, andWS2, pb.WireFormatProtobuf) // initial turn.credentials
	if hub.RuntimeStatus()["android_peers"] != 1 {
		t.Fatalf("expected zombie supersession to keep android_peers=1, got %v", hub.RuntimeStatus()["android_peers"])
	}

	// Verify PushFreshTurnCredentials rotates TURN HMAC credentials cleanly
	if n := hub.PushFreshTurnCredentials(); n != 1 {
		t.Fatalf("expected 1 refreshed peer, got %d", n)
	}
	rotTurn := readEnv(t, andWS2, pb.WireFormatProtobuf)
	if rotTurn.Type != "turn.credentials" {
		t.Fatalf("expected turn.credentials frame, got %s", rotTurn.Type)
	}

	// Connect BOTH iphone-a and iphone-b and register distinct VoIP + Alert tokens
	iosDialer := websocket.Dialer{TLSClientConfig: &tls.Config{RootCAs: caPool, MinVersion: tls.VersionTLS13}}
	iosWSA, _, err := iosDialer.Dial(wsHostURL+"?role=ios&format=json&device_id=iphone-a",
		http.Header{"Authorization": []string{"Bearer " + iosACreds["ios_jwt"]}})
	if err != nil {
		t.Fatal(err)
	}
	defer iosWSA.Close()
	_ = readEnv(t, iosWSA, pb.WireFormatJSON) // sync.snapshot

	iosWSB, _, err := iosDialer.Dial(wsHostURL+"?role=ios&format=json&device_id=iphone-b",
		http.Header{"Authorization": []string{"Bearer " + iosBCreds["ios_jwt"]}})
	if err != nil {
		t.Fatal(err)
	}
	defer iosWSB.Close()
	_ = readEnv(t, iosWSB, pb.WireFormatJSON) // sync.snapshot

	writeEnv(t, iosWSA, &bridgev1.Envelope{
		Seq:  1,
		Type: "push.register",
		Payload: &bridgev1.Envelope_PushTokenRegister{
			PushTokenRegister: &bridgev1.PushTokenRegister{
				VoipPushToken:  "aaaa111122223333",
				AlertPushToken: "bbbb111122223333",
				BundleId:       "com.cellbridge.ios",
			},
		},
	}, pb.WireFormatJSON)
	writeEnv(t, iosWSB, &bridgev1.Envelope{
		Seq:  1,
		Type: "push.register",
		Payload: &bridgev1.Envelope_PushTokenRegister{
			PushTokenRegister: &bridgev1.PushTokenRegister{
				VoipPushToken:  "cccc444455556666",
				AlertPushToken: "dddd444455556666",
				BundleId:       "com.cellbridge.ios",
			},
		},
	}, pb.WireFormatJSON)
	time.Sleep(30 * time.Millisecond)

	// Inbound call arrives -> BOTH iphone-a and iphone-b ring + 2 VoIP pushes dispatched; iphone-a answers -> iphone-b gets answered_on_other_ios_device hangup!
	writeEnv(t, andWS2, &bridgev1.Envelope{
		Seq:  1,
		Type: "call.inbound_ringing",
		Payload: &bridgev1.Envelope_CallInboundRinging{
			CallInboundRinging: &bridgev1.CallInboundRinging{
				CallId:       "call-multi-ios-1",
				CallerNumber: "+8613600001111",
				SimLabel:     "SIM1",
			},
		},
	}, pb.WireFormatProtobuf)
	_ = readEnv(t, iosWSA, pb.WireFormatJSON) // call.inbound_ringing
	_ = readEnv(t, iosWSB, pb.WireFormatJSON) // call.inbound_ringing

	writeEnv(t, iosWSA, &bridgev1.Envelope{
		Seq:  2,
		Type: "call.answer",
		Payload: &bridgev1.Envelope_CallAnswer{
			CallAnswer: &bridgev1.CallAnswer{CallId: "call-multi-ios-1"},
		},
	}, pb.WireFormatJSON)
	_ = readEnv(t, andWS2, pb.WireFormatProtobuf) // call.answer on Android
	elsewhereHangup := readEnv(t, iosWSB, pb.WireFormatJSON)
	if elsewhereHangup.Type != "call.hangup" || elsewhereHangup.GetCallHangup().GetDetail() != "answered_on_other_ios_device" {
		t.Fatalf("expected iphone-b to stop ringing via answered_on_other_ios_device, got %+v", elsewhereHangup)
	}

	// Verify Outbound SMS multi-iOS thread mirroring AND at-most-once Android forwarding on retry!
	writeEnv(t, iosWSA, &bridgev1.Envelope{
		Seq:  3,
		Type: "sms.outbound",
		Payload: &bridgev1.Envelope_SmsOutbound{
			SmsOutbound: &bridgev1.SmsOutbound{
				MsgId:     "out-idem-1",
				SubId:     1,
				Recipient: "+8613800138000",
				Body:      "仅发送一次到运营商",
			},
		},
	}, pb.WireFormatJSON)
	firstAndOut := readEnv(t, andWS2, pb.WireFormatProtobuf)
	if firstAndOut.Type != "sms.outbound" || firstAndOut.GetSmsOutbound().GetMsgId() != "out-idem-1" {
		t.Fatalf("expected Android to receive initial out-idem-1, got %+v", firstAndOut)
	}
	mirroredOnB := readEnv(t, iosWSB, pb.WireFormatJSON)
	if mirroredOnB.Type != "sms.outbound" || mirroredOnB.GetSmsOutbound().GetMsgId() != "out-idem-1" {
		t.Fatalf("expected secondary iOS device iphone-b to receive mirrored sms.outbound, got %+v", mirroredOnB)
	}

	// Simulate iphone-a re-flushing out-idem-1 after transient reconnect BEFORE carrier receipt arrives,
	// followed by a fresh out-idem-2: Android MUST only receive out-idem-2 (no double carrier billing!).
	writeEnv(t, iosWSA, &bridgev1.Envelope{
		Seq:  4,
		Type: "sms.outbound",
		Payload: &bridgev1.Envelope_SmsOutbound{
			SmsOutbound: &bridgev1.SmsOutbound{
				MsgId:     "out-idem-1",
				SubId:     1,
				Recipient: "+8613800138000",
				Body:      "仅发送一次到运营商",
			},
		},
	}, pb.WireFormatJSON)
	writeEnv(t, iosWSA, &bridgev1.Envelope{
		Seq:  5,
		Type: "sms.outbound",
		Payload: &bridgev1.Envelope_SmsOutbound{
			SmsOutbound: &bridgev1.SmsOutbound{
				MsgId:     "out-idem-2",
				SubId:     1,
				Recipient: "+8613800138000",
				Body:      "第二条独立消息",
			},
		},
	}, pb.WireFormatJSON)
	nextAndOut := readEnv(t, andWS2, pb.WireFormatProtobuf)
	if nextAndOut.Type != "sms.outbound" || nextAndOut.GetSmsOutbound().GetMsgId() != "out-idem-2" {
		t.Fatalf("expected duplicate out-idem-1 to be suppressed and Android to receive out-idem-2 next, got %+v", nextAndOut)
	}
	_ = readEnv(t, iosWSB, pb.WireFormatJSON) // mirrored out-idem-2 on iphone-b

	// Wait for call-multi-ios-1's async multi-iOS VoIP PushKit HTTP/2 dispatches (iphone-a + iphone-b = 2) to settle first!
	pushSettleDeadline := time.Now().Add(2 * time.Second)
	for apnsPushCount.Load() < 2 && time.Now().Before(pushSettleDeadline) {
		time.Sleep(5 * time.Millisecond)
	}
	if apnsPushCount.Load() != 2 {
		t.Fatalf("expected 2 VoIP pushes for multi-iOS call-multi-ios-1, got %d", apnsPushCount.Load())
	}

	// Verify out-of-order sub-100ms 1-ring race (call.hangup arriving ahead of call.inbound_ringing)
	// records a tombstone and NEVER dispatches a ghost call.inbound_ringing or PushKit wake!
	apnsBeforeRace := apnsPushCount.Load()
	writeEnv(t, andWS2, &bridgev1.Envelope{
		Seq:  10,
		Type: "call.hangup",
		Payload: &bridgev1.Envelope_CallHangup{
			CallHangup: &bridgev1.CallHangup{
				CallId: "call-1ring-tombstone",
				Reason: bridgev1.HangupReason_HANGUP_REASON_REMOTE_CANCEL,
			},
		},
	}, pb.WireFormatProtobuf)
	_ = readEnv(t, iosWSA, pb.WireFormatJSON) // forwarded early call.hangup (no-op on idle iOS)
	_ = readEnv(t, iosWSB, pb.WireFormatJSON)

	writeEnv(t, andWS2, &bridgev1.Envelope{
		Seq:  11,
		Type: "call.inbound_ringing",
		Payload: &bridgev1.Envelope_CallInboundRinging{
			CallInboundRinging: &bridgev1.CallInboundRinging{
				CallId:       "call-1ring-tombstone",
				CallerNumber: "+8613500009999",
				SimLabel:     "SIM1",
			},
		},
	}, pb.WireFormatProtobuf)
	writeEnv(t, iosWSA, &bridgev1.Envelope{
		Seq:  12,
		Type: "ping",
		Payload: &bridgev1.Envelope_Heartbeat{
			Heartbeat: &bridgev1.Heartbeat{ClientTimeMs: 1730000099000},
		},
	}, pb.WireFormatJSON)
	pongAfterTombstone := readEnv(t, iosWSA, pb.WireFormatJSON)
	if pongAfterTombstone.Type != "pong" {
		t.Fatalf("expected late call.inbound_ringing to be suppressed by tombstone (next frame pong), got %+v", pongAfterTombstone)
	}
	if apnsPushCount.Load() != apnsBeforeRace {
		t.Fatalf("expected 0 VoIP pushes for tombstoned 1-ring call, before=%d after=%d", apnsBeforeRace, apnsPushCount.Load())
	}

	// Verify outbound call.dial immediately inherits SIM slot & carrier label from cached SimStatusSync!
	writeEnv(t, andWS2, &bridgev1.Envelope{
		Seq:  12,
		Type: "sim.status_sync",
		Payload: &bridgev1.Envelope_SimStatusSync{
			SimStatusSync: &bridgev1.SimStatusSync{
				DeviceModel: "Pixel 9",
				Sims: []*bridgev1.SimCardStatus{
					{SlotIndex: 0, SubId: 1, CarrierName: "中国移动", InService: true},
					{SlotIndex: 1, SubId: 2, CarrierName: "中国联通", InService: true},
				},
			},
		},
	}, pb.WireFormatProtobuf)
	_ = readEnv(t, iosWSA, pb.WireFormatJSON) // sim.status_sync
	_ = readEnv(t, iosWSB, pb.WireFormatJSON)

	// Hang up the earlier answered call-multi-ios-1 first so the line is idle before dialing call-out-sim2-meta!
	writeEnv(t, iosWSA, &bridgev1.Envelope{
		Seq:  13,
		Type: "call.hangup",
		Payload: &bridgev1.Envelope_CallHangup{
			CallHangup: &bridgev1.CallHangup{
				CallId: "call-multi-ios-1",
				Reason: bridgev1.HangupReason_HANGUP_REASON_IOS_HANGUP,
			},
		},
	}, pb.WireFormatJSON)
	_ = readEnv(t, andWS2, pb.WireFormatProtobuf) // call.hangup(call-multi-ios-1) on Android

	writeEnv(t, iosWSA, &bridgev1.Envelope{
		Seq:  14,
		Type: "call.dial",
		Payload: &bridgev1.Envelope_CallDial{
			CallDial: &bridgev1.CallDial{
				CallId:       "call-out-sim2-meta",
				SubId:        2,
				CalleeNumber: "10010",
			},
		},
	}, pb.WireFormatJSON)
	_ = readEnv(t, andWS2, pb.WireFormatProtobuf) // call.dial on Android
	writeEnv(t, iosWSA, &bridgev1.Envelope{
		Seq:  15,
		Type: "call.hangup",
		Payload: &bridgev1.Envelope_CallHangup{
			CallHangup: &bridgev1.CallHangup{
				CallId: "call-out-sim2-meta",
				Reason: bridgev1.HangupReason_HANGUP_REASON_IOS_HANGUP,
			},
		},
	}, pb.WireFormatJSON)
	_ = readEnv(t, andWS2, pb.WireFormatProtobuf) // call.hangup on Android

	recentLogs, err := st.ListRecentCalls(ctx, 0, 10)
	if err != nil {
		t.Fatal(err)
	}
	var foundSim2Call *bridgev1.CallLogEntry
	for _, entry := range recentLogs {
		if entry.GetCallId() == "call-out-sim2-meta" {
			foundSim2Call = entry
			break
		}
	}
	if foundSim2Call == nil || foundSim2Call.GetSimLabel() != "SIM2 中国联通" || foundSim2Call.GetSlotIndex() != 1 {
		t.Fatalf("expected call-out-sim2-meta to persist SimLabel='SIM2 中国联通' SlotIndex=1, got %+v", foundSim2Call)
	}

	// Verify PairedDevice registry lists all 3 devices, then revoke iphone-b!
	pairedList, err := st.ListPairedDevices(ctx)
	if err != nil || len(pairedList) != 3 {
		t.Fatalf("expected 3 paired devices, got %d (err=%v)", len(pairedList), err)
	}
	revokedOK, err := st.RevokeDevice(ctx, "iphone-b")
	if err != nil || !revokedOK {
		t.Fatalf("RevokeDevice(iphone-b) failed: ok=%v err=%v", revokedOK, err)
	}
	if evicted := hub.EvictDevice("iphone-b"); evicted != 1 {
		t.Fatalf("expected EvictDevice(iphone-b) to evict 1 live session, got %d", evicted)
	}

	// Revoked iphone-b JWT MUST be rejected with 403 Forbidden even if attacker spoofs ?device_id=iphone-spoofed!
	_, badResp, dialErr := iosDialer.Dial(wsHostURL+"?role=ios&format=json&device_id=iphone-spoofed",
		http.Header{"Authorization": []string{"Bearer " + iosBCreds["ios_jwt"]}})
	if dialErr == nil || badResp == nil || badResp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 Forbidden for revoked JWT with spoofed device_id, resp=%v err=%v", badResp, dialErr)
	}

	// Re-enrolling iphone-b with a fresh pairing code issues a NEW JWT that works, while the OLD JWT remains permanently blocked!
	code3, _ := GenerateEnrollmentCode()
	_ = st.CreateEnrollmentToken(ctx, code3, "re-enroll-b", 1*time.Hour)
	iosBNew := enroll(code3, "ios", "iphone-b")

	_, oldResp, oldErr := iosDialer.Dial(wsHostURL+"?role=ios&format=json&device_id=iphone-b",
		http.Header{"Authorization": []string{"Bearer " + iosBCreds["ios_jwt"]}})
	if oldErr == nil || oldResp == nil || oldResp.StatusCode != http.StatusForbidden {
		t.Fatalf("expected OLD revoked JWT to remain permanently blocked after re-enrollment, resp=%v", oldResp)
	}

	// Attempting to spoof ?device_id=iphone-a using iphone-b's enrolled JWT MUST stay bound to iphone-b
	// and NEVER evict iphone-a's live session!
	iosWSBNew, _, newErr := iosDialer.Dial(wsHostURL+"?role=ios&format=json&device_id=iphone-a",
		http.Header{"Authorization": []string{"Bearer " + iosBNew["ios_jwt"]}})
	if newErr != nil {
		t.Fatalf("expected NEW re-enrolled JWT for iphone-b to succeed: %v", newErr)
	}
	_ = readEnv(t, iosWSBNew, pb.WireFormatJSON) // sync.snapshot
	if hub.RuntimeStatus()["ios_peers"] != 2 {
		t.Fatalf("expected enrolled iphone-b JWT to remain locked to Sub=iphone-b without evicting iphone-a (ios_peers=2), got %v",
			hub.RuntimeStatus()["ios_peers"])
	}
	writeEnv(t, iosWSA, &bridgev1.Envelope{
		Seq:  99,
		Type: "ping",
		Payload: &bridgev1.Envelope_Heartbeat{
			Heartbeat: &bridgev1.Heartbeat{ClientTimeMs: 1730000999000},
		},
	}, pb.WireFormatJSON)
	if stillAlivePong := readEnv(t, iosWSA, pb.WireFormatJSON); stillAlivePong.Type != "pong" {
		t.Fatalf("expected iphone-a session to remain alive and receive pong, got %+v", stillAlivePong)
	}
	_ = iosWSBNew.Close()

	// Verify built-in ISO/IEC 18004 QR generator & FormatEnrollmentBanner across V2..V10 payloads!
	fullEnrollBanner := FormatEnrollmentBanner(
		"https://bridge.cellbridge.example.com:8443",
		"CB-1234-5678-ABCD-EF01",
		"0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
		30*time.Minute,
	)
	if !strings.Contains(fullEnrollBanner, "█") || !strings.Contains(fullEnrollBanner, "cellbridge://enroll?") {
		t.Fatalf("expected FormatEnrollmentBanner to embed UTF-8 half-block QR code, got:\n%s", fullEnrollBanner)
	}
	for _, sampleLen := range []int{15, 65, 165, 255} {
		sample := "cellbridge://enroll?p=" + strings.Repeat("A", sampleLen)
		mat, qrErr := EncodeQRMatrix(sample)
		if qrErr != nil || len(mat) < 21 || len(mat) != len(mat[0]) {
			t.Fatalf("EncodeQRMatrix(len=%d) failed: size=%d err=%v", len(sample), len(mat), qrErr)
		}
	}
}
