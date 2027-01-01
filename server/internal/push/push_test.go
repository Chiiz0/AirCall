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

	// Verify Direct .p8 SystemAlert / Missed-Call Alert is ALSO E2EE sealed when SMSAESKey is present!
	missedAlert := &bridgev1.SystemAlert{
		AlertId:     "alert-missed-001",
		Severity:    "info",
		Title:       "未接来电",
		Body:        "[SIM1] +8613688889999 来电已挂断",
		TimestampMs: 1730000005000,
	}
	if err := sender.SendSystemAlert(ctx, "cafebabe02", "com.cellbridge.ios", false, missedAlert); err != nil {
		t.Fatalf("SendSystemAlert failed: %v", err)
	}

	mu.Lock()
	defer mu.Unlock()
	if len(captured) != 3 {
		t.Fatalf("expected exactly 3 HTTP/2 APNs requests, got %d", len(captured))
	}

	// Check request 1: VoIP PushKit (Zero-Knowledge even in Direct .p8 mode!)
	r1 := captured[0]
	if strings.Contains(string(r1.Body), "13800138000") || strings.Contains(string(r1.Body), "cellbridge_voip") {
		t.Fatalf("ZERO-KNOWLEDGE VIOLATION: Direct .p8 VoIP push leaked plaintext caller metadata: %s", string(r1.Body))
	}
	var voipWire map[string]any
	if err := json.Unmarshal(r1.Body, &voipWire); err != nil {
		t.Fatalf("unmarshal voip body: %v", err)
	}
	decDirectVoIP, err := DecryptVoIPPayload(aesKey, voipWire["encrypted_voip"].(string))
	if err != nil || decDirectVoIP.CallerNumber != "+8613800138000" || decDirectVoIP.CallID != "call-uuid-001" {
		t.Fatalf("DecryptVoIPPayload(direct) mismatch: %+v err=%v", decDirectVoIP, err)
	}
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
	if strings.Contains(string(r2.Body), "849201") || strings.Contains(string(r2.Body), "95555") || strings.Contains(string(r2.Body), "中国联通") {
		t.Fatalf("SECURITY VIOLATION: plaintext OTP or sender/carrier leaked in raw APNs payload: %s", string(r2.Body))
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

	// Check request 3: Direct .p8 E2EE System / Missed-Call Alert
	rAlert := captured[2]
	if strings.Contains(string(rAlert.Body), "13688889999") {
		t.Fatalf("SECURITY VIOLATION: missed-call caller number leaked in Direct .p8 APNs alert: %s", string(rAlert.Body))
	}
	var alertWire map[string]any
	if err := json.Unmarshal(rAlert.Body, &alertWire); err != nil {
		t.Fatalf("unmarshal direct alert: %v", err)
	}
	decDirectAlert, err := DecryptAlertPayload(aesKey, alertWire["encrypted_alert"].(string))
	if err != nil || !strings.Contains(decDirectAlert.Body, "+8613688889999") {
		t.Fatalf("DecryptAlertPayload(direct) mismatch: %+v err=%v", decDirectAlert, err)
	}

	// Check request 4: Oversized (>4KB) SDPOffer is automatically stripped so Apple PushKit never returns HTTP 413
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

	// Verify server-level Config.Sandbox flag resolves SandboxAPNsEndpoint even when registration sandbox=false
	sbSender, err := NewSender(Config{Sandbox: true})
	if err != nil {
		t.Fatal(err)
	}
	if got := sbSender.resolveBaseURL(false); got != SandboxAPNsEndpoint {
		t.Fatalf("expected Config.Sandbox=true to select %s, got %s", SandboxAPNsEndpoint, got)
	}
	_ = tls.VersionTLS13
}

func TestAPNsDeadToken410ReturnsErrInvalidPushToken(t *testing.T) {
	p8PEM, _ := generateTestP8PEM(t)
	var (
		mu         sync.Mutex
		statusCode = http.StatusGone
		reason     = "Unregistered"
	)

	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		code := statusCode
		rsn := reason
		mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(code)
		_, _ = w.Write([]byte(`{"reason":"` + rsn + `"}`))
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
	})
	if err != nil {
		t.Fatal(err)
	}

	ctx := context.Background()
	sampleAlert := &bridgev1.SystemAlert{AlertId: "a-1", Title: "Title", Body: "Body"}
	err = sender.SendSystemAlert(ctx, "deadtoken01", "com.cellbridge.ios", false, sampleAlert)
	if !errors.Is(err, ErrInvalidPushToken) {
		t.Fatalf("expected 410 Unregistered to match ErrInvalidPushToken, got: %v", err)
	}

	mu.Lock()
	statusCode = http.StatusBadRequest
	reason = "BadDeviceToken"
	mu.Unlock()
	err = sender.SendSystemAlert(ctx, "deadtoken02", "com.cellbridge.ios", false, sampleAlert)
	if !errors.Is(err, ErrInvalidPushToken) {
		t.Fatalf("expected 400 BadDeviceToken to match ErrInvalidPushToken, got: %v", err)
	}

	mu.Lock()
	statusCode = http.StatusInternalServerError
	reason = "InternalServerError"
	mu.Unlock()
	err = sender.SendSystemAlert(ctx, "validtoken03", "com.cellbridge.ios", false, sampleAlert)
	if err == nil || errors.Is(err, ErrInvalidPushToken) {
		t.Fatalf("expected 500 InternalServerError NOT to match ErrInvalidPushToken, got: %v", err)
	}
}

func TestZeroKnowledgePushRelayEndToEnd(t *testing.T) {
	p8PEM, _ := generateTestP8PEM(t)
	aesKey := make([]byte, 32)
	_, _ = rand.Read(aesKey)

	var (
		mu             sync.Mutex
		appleStatus    = http.StatusOK
		appleReason    = ""
		appleAPNsCalls [][]byte
	)

	// 1. Mock Apple HTTP/2 APNs upstream
	appleSrv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		mu.Lock()
		code := appleStatus
		rsn := appleReason
		appleAPNsCalls = append(appleAPNsCalls, b)
		mu.Unlock()
		if code != http.StatusOK {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(code)
			_, _ = w.Write([]byte(`{"reason":"` + rsn + `"}`))
			return
		}
		w.WriteHeader(http.StatusOK)
	}))
	appleSrv.EnableHTTP2 = true
	appleSrv.StartTLS()
	defer appleSrv.Close()

	appleClientTLS := appleSrv.Client().Transport.(*http.Transport).TLSClientConfig.Clone()
	appleClientTLS.NextProtos = []string{"h2"}

	// 2. Official Zero-Knowledge App Store Push Relay (holds .p8 key, NEVER holds user AES key)
	relay, err := NewRelayServer(RelayServerConfig{
		AllowedBundleID: "com.cellbridge.ios",
		APNs: Config{
			P8KeyPEM:         p8PEM,
			KeyID:            "RELAYKEY01",
			TeamID:           "RELAYTEAM1",
			DefaultBundleID:  "com.cellbridge.ios",
			EndpointOverride: appleSrv.URL,
			TLSConfig:        appleClientTLS,
		},
	})
	if err != nil {
		t.Fatalf("NewRelayServer: %v", err)
	}

	var relayWireBodies [][]byte
	relayHTTP := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/v1/push" {
			raw, _ := io.ReadAll(r.Body)
			mu.Lock()
			relayWireBodies = append(relayWireBodies, raw)
			mu.Unlock()
			r.Body = io.NopCloser(strings.NewReader(string(raw)))
		}
		relay.Handler().ServeHTTP(w, r)
	}))
	defer relayHTTP.Close()

	// 3. Self-Hosted User Server (NO .p8 key! Uses RelayEndpoint + private AES-256-GCM key)
	selfHostedSender, err := NewSender(Config{
		RelayEndpoint:   relayHTTP.URL,
		RelayHTTPClient: relayHTTP.Client(),
		SMSAESKey:       aesKey,
	})
	if err != nil {
		t.Fatalf("NewSender(relay): %v", err)
	}
	if selfHostedSender.DirectEnabled() || !selfHostedSender.RelayEnabled() || !selfHostedSender.Enabled() {
		t.Fatalf("unexpected sender mode flags: direct=%v relay=%v enabled=%v",
			selfHostedSender.DirectEnabled(), selfHostedSender.RelayEnabled(), selfHostedSender.Enabled())
	}

	ctx := context.Background()
	voipCall := VoIPCallPayload{
		CallID:       "call-e2ee-relay-1",
		CallerNumber: "+8613700009999",
		CallerName:   "Private Caller",
		SubID:        2,
		SlotIndex:    1,
		SimLabel:     "SIM2 联通",
		SDPOffer:     "v=0\r\no=- 9 9 IN IP4 127.0.0.1\r\n",
	}
	if err := selfHostedSender.SendVoIPIncomingCall(ctx, "aabbccddeeff0011", "com.cellbridge.ios", false, voipCall); err != nil {
		t.Fatalf("SendVoIPIncomingCall via relay: %v", err)
	}

	// Verify a second relay attempt with the same dedup_id is rejected by RelayServer (409 Conflict -> ErrDuplicateVoIPPush)
	secondSender, _ := NewSender(Config{
		RelayEndpoint:   relayHTTP.URL,
		RelayHTTPClient: relayHTTP.Client(),
		SMSAESKey:       aesKey,
	})
	if err := secondSender.SendVoIPIncomingCall(ctx, "aabbccddeeff0011", "com.cellbridge.ios", false, voipCall); !errors.Is(err, ErrDuplicateVoIPPush) {
		t.Fatalf("expected RelayServer to block duplicate VoIP dedup_id with ErrDuplicateVoIPPush, got: %v", err)
	}

	// Verify SMS & SystemAlert over Zero-Knowledge Relay
	sms := &bridgev1.SmsInbound{
		MsgId:    "sms-relay-1",
		Sender:   "10690000",
		Body:     "【Steam】您的登录验证码为 778899",
		SimLabel: "SIM1",
	}
	if err := selfHostedSender.SendEncryptedSMSAlert(ctx, "aabbccddeeff0022", "com.cellbridge.ios", false, sms); err != nil {
		t.Fatalf("SendEncryptedSMSAlert via relay: %v", err)
	}
	sysAlert := &bridgev1.SystemAlert{
		AlertId:  "alert-relay-1",
		Severity: "CRITICAL",
		Title:    "高温断充保护",
		Body:     "电池温度 42.6°C",
	}
	if err := selfHostedSender.SendSystemAlert(ctx, "aabbccddeeff0022", "com.cellbridge.ios", false, sysAlert); err != nil {
		t.Fatalf("SendSystemAlert via relay: %v", err)
	}

	mu.Lock()
	if len(relayWireBodies) < 3 || len(appleAPNsCalls) != 3 {
		mu.Unlock()
		t.Fatalf("expected >=3 relay requests and 3 Apple APNs deliveries, got relay=%d apple=%d", len(relayWireBodies), len(appleAPNsCalls))
	}
	// ZERO-KNOWLEDGE ASSERTION: Neither Relay wire body nor Apple APNs body may contain caller number, OTP, or alert text!
	for idx, raw := range append(append([][]byte{}, relayWireBodies...), appleAPNsCalls...) {
		s := string(raw)
		if strings.Contains(s, "13700009999") || strings.Contains(s, "778899") || strings.Contains(s, "42.6") {
			mu.Unlock()
			t.Fatalf("ZERO-KNOWLEDGE VIOLATION at payload #%d: sensitive plaintext leaked: %s", idx, s)
		}
	}

	var voipAPNs map[string]any
	_ = json.Unmarshal(appleAPNsCalls[0], &voipAPNs)
	var alertAPNs map[string]any
	_ = json.Unmarshal(appleAPNsCalls[2], &alertAPNs)
	mu.Unlock()

	openedVoIP, err := DecryptVoIPPayload(aesKey, voipAPNs["encrypted_voip"].(string))
	if err != nil || openedVoIP.CallerNumber != "+8613700009999" || openedVoIP.CallID != "call-e2ee-relay-1" {
		t.Fatalf("DecryptVoIPPayload mismatch: %+v, err=%v", openedVoIP, err)
	}
	openedAlert, err := DecryptAlertPayload(aesKey, alertAPNs["encrypted_alert"].(string))
	if err != nil || openedAlert.Title != "高温断充保护" {
		t.Fatalf("DecryptAlertPayload mismatch: %+v, err=%v", openedAlert, err)
	}

	// Verify 410 Gone from Apple propagates cleanly through RelayServer back to selfHostedSender as ErrInvalidPushToken
	mu.Lock()
	appleStatus = http.StatusGone
	appleReason = "Unregistered"
	mu.Unlock()
	if err := selfHostedSender.SendSystemAlert(ctx, "deadbeefcafebabe9900", "com.cellbridge.ios", false, sysAlert); !errors.Is(err, ErrInvalidPushToken) {
		t.Fatalf("expected 410 Gone through RelayServer to return ErrInvalidPushToken, got: %v", err)
	}
}

func TestTrustedProxyClientIPResolutionAndAntiSpoofing(t *testing.T) {
	nets, err := ParseTrustedProxyNets([]string{"10.10.0.0/16, 172.16.5.4"})
	if err != nil {
		t.Fatalf("ParseTrustedProxyNets: %v", err)
	}

	// 1. Untrusted public peer attempting to spoof X-Forwarded-For & CF-Connecting-IP MUST be ignored!
	spoofReq := httptest.NewRequest(http.MethodPost, "/v1/push", nil)
	spoofReq.RemoteAddr = "198.51.100.50:54321"
	spoofReq.Header.Set("X-Forwarded-For", "1.2.3.4")
	spoofReq.Header.Set("CF-Connecting-IP", "5.6.7.8")
	if got := ResolveClientIP(spoofReq, nets); got != "198.51.100.50" {
		t.Fatalf("expected untrusted peer spoofed headers to be ignored (want 198.51.100.50), got %q", got)
	}

	// 2. Trusted loopback reverse proxy (127.0.0.1) behind trusted upstream proxy (10.10.1.2):
	// right-to-left X-Forwarded-For traversal skips trusted 10.10.1.2 and stops at real client 203.0.113.77,
	// ignoring attacker's spoofed left-most 1.1.1.1!
	proxyReq := httptest.NewRequest(http.MethodPost, "/v1/push", nil)
	proxyReq.RemoteAddr = "127.0.0.1:43210"
	proxyReq.Header.Set("X-Forwarded-For", "1.1.1.1, 203.0.113.77, 10.10.1.2")
	if got := ResolveClientIP(proxyReq, nets); got != "203.0.113.77" {
		t.Fatalf("expected right-to-left trusted proxy hop resolution to return 203.0.113.77, got %q", got)
	}
}
