package push

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
	"math/big"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"

	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
)

func generateTestP8PEM(t *testing.T) ([]byte, *ecdsa.PublicKey) {
	t.Helper()
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("generate p256 key: %v", err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(priv)
	if err != nil {
		t.Fatalf("marshal pkcs8: %v", err)
	}
	return pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}), &priv.PublicKey
}

func TestPushKitIronLawAndEncryptedSMSAlert(t *testing.T) {
	p8PEM, pubKey := generateTestP8PEM(t)
	aesKey := make([]byte, 32)
	_, _ = rand.Read(aesKey)

	type capturedReq struct {
		Proto   string
		Path    string
		Headers http.Header
		Body    []byte
	}
	var (
		mu       sync.Mutex
		captured []capturedReq
	)

	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		mu.Lock()
		captured = append(captured, capturedReq{
			Proto:   r.Proto,
			Path:    r.URL.Path,
			Headers: r.Header.Clone(),
			Body:    b,
		})
		mu.Unlock()
		w.WriteHeader(http.StatusOK)
	}))
	srv.EnableHTTP2 = true
	srv.StartTLS()
	defer srv.Close()

	clientTLS := srv.Client().Transport.(*http.Transport).TLSClientConfig.Clone()
	clientTLS.NextProtos = []string{"h2"}

	sender, err := NewSender(Config{
		P8KeyPEM:         p8PEM,
		KeyID:            "ABC1234567",
		TeamID:           "TEAM987654",
		DefaultBundleID:  "com.cellbridge.ios",
		EndpointOverride: srv.URL,
		TLSConfig:        clientTLS,
		SMSAESKey:        aesKey,
	})
	if err != nil {
		t.Fatalf("NewSender failed: %v", err)
	}

	ctx := context.Background()
	voipCall := VoIPCallPayload{
		CallID:       "call-uuid-001",
		CallerNumber: "+8613800138000",
		SimLabel:     "SIM1 中国移动",
		SubID:        1,
		SDPOffer:     "v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\n",
	}

	if err := sender.SendVoIPIncomingCall(ctx, "deadbeef01", "com.cellbridge.ios", false, voipCall); err != nil {
		t.Fatalf("SendVoIPIncomingCall failed: %v", err)
	}

	// Second VoIP push for same CallID MUST fail immediately with ErrDuplicateVoIPPush!
	err = sender.SendVoIPIncomingCall(ctx, "deadbeef01", "com.cellbridge.ios", false, voipCall)
	if !errors.Is(err, ErrDuplicateVoIPPush) {
		t.Fatalf("expected ErrDuplicateVoIPPush on 2nd push, got: %v", err)
	}

	// Verify encrypted OTP SMS alert push
	sms := &bridgev1.SmsInbound{
		MsgId:       "sms-001",
		SubId:       2,
		SlotIndex:   1,
		SimLabel:    "SIM2 中国联通",
		Sender:      "95555",
		Body:        "【招商银行】您的验证码是 849201，切勿泄露。",
		TimestampMs: 1730000000000,
	}
	if err := sender.SendEncryptedSMSAlert(ctx, "cafebabe02", "com.cellbridge.ios", false, sms); err != nil {
		t.Fatalf("SendEncryptedSMSAlert failed: %v", err)
	}

	mu.Lock()
	defer mu.Unlock()
	if len(captured) != 2 {
		t.Fatalf("expected exactly 2 HTTP/2 APNs requests, got %d", len(captured))
	}

	// Check request 1: VoIP PushKit
	r1 := captured[0]
	if r1.Proto != "HTTP/2.0" {
		t.Errorf("expected HTTP/2.0, got %s", r1.Proto)
	}
	if got := r1.Headers.Get("apns-push-type"); got != "voip" {
		t.Errorf("want apns-push-type=voip, got %q", got)
	}
	if got := r1.Headers.Get("apns-topic"); got != "com.cellbridge.ios.voip" {
		t.Errorf("want apns-topic=com.cellbridge.ios.voip, got %q", got)
	}
	if got := r1.Headers.Get("apns-expiration"); got != "0" {
		t.Errorf("want apns-expiration=0, got %q", got)
	}
	if got := r1.Headers.Get("apns-priority"); got != "10" {
		t.Errorf("want apns-priority=10, got %q", got)
	}

	// Verify ES256 JWT cryptographic signature
	authHdr := strings.TrimPrefix(r1.Headers.Get("authorization"), "bearer ")
	parts := strings.Split(authHdr, ".")
	if len(parts) != 3 {
		t.Fatalf("invalid ES256 JWT format: %s", authHdr)
	}
	sigBytes, err := base64.RawURLEncoding.DecodeString(parts[2])
	if err != nil || len(sigBytes) != 64 {
		t.Fatalf("expected 64-byte raw R||S ES256 signature, len=%d err=%v", len(sigBytes), err)
	}
	digest := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	rInt := new(big.Int).SetBytes(sigBytes[:32])
	sInt := new(big.Int).SetBytes(sigBytes[32:])
	if !ecdsa.Verify(pubKey, digest[:], rInt, sInt) {
		t.Fatalf("ES256 APNs JWT signature failed P-256 verification")
	}

	// Check request 2: Encrypted Time-Sensitive SMS Alert
	r2 := captured[1]
	if strings.Contains(string(r2.Body), "849201") {
		t.Fatalf("SECURITY VIOLATION: plaintext OTP 849201 leaked in raw APNs payload!")
	}
	var apnsMap map[string]any
	if err := json.Unmarshal(r2.Body, &apnsMap); err != nil {
		t.Fatalf("unmarshal alert body: %v", err)
	}
	aps := apnsMap["aps"].(map[string]any)
	if aps["interruption-level"] != "time-sensitive" {
		t.Errorf("expected time-sensitive interruption-level, got %v", aps["interruption-level"])
	}
	if int(aps["mutable-content"].(float64)) != 1 {
		t.Errorf("expected mutable-content=1, got %v", aps["mutable-content"])
	}

	decrypted, err := DecryptSMSPayload(aesKey, apnsMap["encrypted_sms"].(string))
	if err != nil {
		t.Fatalf("DecryptSMSPayload failed: %v", err)
	}
	if decrypted.Body != sms.Body || decrypted.Sender != "95555" {
		t.Fatalf("decrypted SMS mismatch: %+v", decrypted)
	}

	// Check request 3: Oversized (>4KB) SDPOffer is automatically stripped so Apple PushKit never returns HTTP 413
	mu.Unlock()
	hugeCall := VoIPCallPayload{
		CallID:       "call-uuid-huge-sdp",
		CallerNumber: "+8613900001111",
		SimLabel:     "SIM1",
		SDPOffer:     strings.Repeat("a=candidate:1 1 UDP 2130706431 192.0.2.1 50000 typ host\r\n", 90),
	}
	if err := sender.SendVoIPIncomingCall(ctx, "deadbeef01", "com.cellbridge.ios", false, hugeCall); err != nil {
		t.Fatalf("SendVoIPIncomingCall(hugeCall) failed: %v", err)
	}
	mu.Lock()
	r3 := captured[len(captured)-1]
	if len(r3.Body) >= 4096 {
		t.Fatalf("PushKit payload exceeded Apple 4KB limit: %d bytes", len(r3.Body))
	}
	_ = tls.VersionTLS13
}
