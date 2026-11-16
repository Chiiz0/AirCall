package signaling

import (
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/pem"
	"net/http"
	"net/http/httptest"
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
	_ = ws.SetReadDeadline(time.Now().Add(4 * time.Second))
	_, raw, err := ws.ReadMessage()
	if err != nil {
		t.Fatalf("ws ReadMessage failed: %v", err)
	}
	env, err := pb.DecodeEnvelope(raw, format)
	if err != nil {
		t.Fatalf("DecodeEnvelope failed: %v", err)
	}
	return env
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

	time.Sleep(50 * time.Millisecond)
	// Disconnect iOS to simulate locked/killed background state!
	_ = iosWS.Close()
	time.Sleep(50 * time.Millisecond)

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

	time.Sleep(80 * time.Millisecond)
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

	time.Sleep(60 * time.Millisecond)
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

	time.Sleep(60 * time.Millisecond)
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
}
