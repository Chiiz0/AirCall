package push

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"

	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
	"github.com/google/uuid"
	"golang.org/x/net/http2"
)

const (
	ProductionAPNsEndpoint = "https://api.push.apple.com"
	SandboxAPNsEndpoint    = "https://api.sandbox.push.apple.com"
	tokenRefreshWindow     = 50 * time.Minute
)

// Config configures the dual-channel Apple HTTP/2 PushKit + APNs sender.
type Config struct {
	P8KeyPath       string // Path to Apple APNs AuthKey_XXXXXXXXXX.p8
	P8KeyPEM        []byte // Optional inline .p8 PEM bytes (useful for Docker secrets / tests)
	KeyID           string // 10-character Apple Key ID
	TeamID          string // 10-character Apple Developer Team ID
	DefaultBundleID string // e.g. "com.cellbridge.ios"
	Sandbox         bool
	EndpointOverride string       // Optional custom base URL for integration tests
	RelayEndpoint    string       // Optional zero-knowledge App Store Push Relay URL (when self-hosting without an Apple .p8 key)
	RelayHTTPClient  *http.Client // Optional HTTP client override for RelayEndpoint tests
	TLSConfig        *tls.Config  // Optional custom TLS config for test HTTP/2 servers
	SMSAESKey        []byte       // 32-byte AES-256-GCM pre-shared key for E2EE VoIP & SMS push encryption
	Logger           *slog.Logger
}

// VoIPCallPayload carries incoming call metadata inside a single PushKit VoIP wake push.
type VoIPCallPayload struct {
	CallID       string `json:"call_id"`
	CallerNumber string `json:"caller_number"`
	CallerName   string `json:"caller_name,omitempty"`
	SubID        int32  `json:"sub_id"`
	SlotIndex    int32  `json:"slot_index"`
	SimLabel     string `json:"sim_label"`
	SDPOffer     string `json:"sdp_offer,omitempty"`
	SentAtMs     int64  `json:"sent_at_ms"`
}

// Sender dispatches PushKit VoIP wakeups and encrypted Time-Sensitive APNs alerts over HTTP/2.
type Sender struct {
	cfg             Config
	privKey         *ecdsa.PrivateKey
	httpClient      *http.Client
	relayHTTPClient *http.Client
	log             *slog.Logger

	mu          sync.Mutex
	cachedJWT   string
	jwtIssuedAt time.Time

	// Guard ensuring we NEVER send more than one VoIP push per CallID (PushKit Iron Law).
	sentVoIPCalls map[string]time.Time
}

// NewSender initializes an HTTP/2 APNs & PushKit sender. If no .p8 key is configured,
// Sender operates in dry-run logging mode so local development works out of the box.
func NewSender(cfg Config) (*Sender, error) {
	log := cfg.Logger
	if log == nil {
		log = slog.Default()
	}

	var privKey *ecdsa.PrivateKey
	pemBytes := cfg.P8KeyPEM
	if len(pemBytes) == 0 && cfg.P8KeyPath != "" {
		raw, err := os.ReadFile(cfg.P8KeyPath)
		if err != nil {
			return nil, fmt.Errorf("read apns .p8 key %q: %w", cfg.P8KeyPath, err)
		}
		pemBytes = raw
	}
	if len(pemBytes) > 0 {
		key, err := parseP8PrivateKey(pemBytes)
		if err != nil {
			return nil, err
		}
		privKey = key
	}

	if len(pemBytes) > 0 && len(cfg.SMSAESKey) != 32 {
		log.Warn("APNs enabled without 32-byte SMSAESKey; configure --sms-aes-key-b64 for end-to-end encrypted SMS pushes")
	}

	tlsCfg := cfg.TLSConfig
	if tlsCfg == nil {
		tlsCfg = &tls.Config{MinVersion: tls.VersionTLS12}
	}
	h2Transport := &http2.Transport{
		TLSClientConfig: tlsCfg,
		ReadIdleTimeout: 30 * time.Second,
		PingTimeout:     10 * time.Second,
	}

	relayClient := cfg.RelayHTTPClient
	if relayClient == nil {
		relayClient = &http.Client{Timeout: 10 * time.Second}
	}

	return &Sender{
		cfg:     cfg,
		privKey: privKey,
		httpClient: &http.Client{
			Transport: h2Transport,
			Timeout:   10 * time.Second,
		},
		relayHTTPClient: relayClient,
		log:             log,
		sentVoIPCalls:   make(map[string]time.Time),
	}, nil
}

// DirectEnabled reports whether a local Apple .p8 signing key is configured.
func (s *Sender) DirectEnabled() bool {
	return s.privKey != nil && s.cfg.KeyID != "" && s.cfg.TeamID != ""
}

// RelayEnabled reports whether a zero-knowledge App Store Push Relay URL is configured.
func (s *Sender) RelayEnabled() bool {
	return strings.TrimSpace(s.cfg.RelayEndpoint) != ""
}

// Enabled reports whether either direct .p8 APNs or zero-knowledge Push Relay is active.
func (s *Sender) Enabled() bool {
	return s.DirectEnabled() || s.RelayEnabled()
}

func parseP8PrivateKey(pemBytes []byte) (*ecdsa.PrivateKey, error) {
	block, _ := pem.Decode(pemBytes)
	if block == nil {
		return nil, errors.New("invalid PEM block in .p8 key")
	}
	parsed, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		if ecKey, ecErr := x509.ParseECPrivateKey(block.Bytes); ecErr == nil {
			return ecKey, nil
		}
		return nil, fmt.Errorf("parse pkcs8 .p8 key: %w", err)
	}
	ecKey, ok := parsed.(*ecdsa.PrivateKey)
	if !ok {
		return nil, errors.New(".p8 key is not an ECDSA P-256 private key")
	}
	return ecKey, nil
}

// bearerToken generates or returns a cached ES256 APNs provider token (RFC 7518 64-byte R||S signature).
func (s *Sender) bearerToken() (string, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	now := time.Now()
	if s.cachedJWT != "" && now.Sub(s.jwtIssuedAt) < tokenRefreshWindow {
		return s.cachedJWT, nil
	}
	if s.privKey == nil {
		return "", errors.New("apns .p8 private key not configured")
	}

	headerJSON, _ := json.Marshal(map[string]string{
		"alg": "ES256",
		"kid": s.cfg.KeyID,
	})
	claimsJSON, _ := json.Marshal(map[string]any{
		"iss": s.cfg.TeamID,
		"iat": now.Unix(),
	})

	signingInput := base64.RawURLEncoding.EncodeToString(headerJSON) + "." +
		base64.RawURLEncoding.EncodeToString(claimsJSON)

	digest := sha256.Sum256([]byte(signingInput))
	r, sigS, err := ecdsa.Sign(rand.Reader, s.privKey, digest[:])
	if err != nil {
		return "", fmt.Errorf("sign apns jwt: %w", err)
	}

	// JWS ES256 requires fixed-width 32-byte big-endian R concatenated with 32-byte big-endian S.
	rawSig := make([]byte, 64)
	r.FillBytes(rawSig[0:32])
	sigS.FillBytes(rawSig[32:64])

	jwt := signingInput + "." + base64.RawURLEncoding.EncodeToString(rawSig)
	s.cachedJWT = jwt
	s.jwtIssuedAt = now
	return jwt, nil
}

func (s *Sender) resolveBaseURL(sandbox bool) string {
	return s.apnsEndpointForEnv(s.cfg.Sandbox || sandbox)
}

func (s *Sender) apnsEndpointForEnv(useSandbox bool) string {
	if s.cfg.EndpointOverride != "" {
		return strings.TrimRight(s.cfg.EndpointOverride, "/")
	}
	if useSandbox {
		return SandboxAPNsEndpoint
	}
	return ProductionAPNsEndpoint
}

func (s *Sender) resolveBundleID(override string) string {
	if override != "" {
		return override
	}
	return s.cfg.DefaultBundleID
}

// ErrDuplicateVoIPPush is returned if code attempts to send a second PushKit push for the same callId.
var ErrDuplicateVoIPPush = errors.New("voip push already dispatched for call_id; refusing second push per PushKit Iron Law")

// ErrInvalidPushToken is returned when Apple APNs reports 410 Unregistered or 400 BadDeviceToken so the store can purge stale tokens.
var ErrInvalidPushToken = errors.New("apns device token unregistered or invalid")

// SendVoIPIncomingCall sends a single high-priority non-expiring PushKit VoIP push to wake iOS for an incoming call.
// Enforces the PushKit Iron Law: at most ONE VoIP push is ever transmitted per callId.
func (s *Sender) SendVoIPIncomingCall(ctx context.Context, deviceToken, bundleID string, sandbox bool, call VoIPCallPayload) error {
	if call.CallID == "" {
		return errors.New("call_id is required for VoIP push")
	}

	voipDedupKey := call.CallID + "|" + strings.ToLower(strings.TrimSpace(deviceToken))
	s.mu.Lock()
	// Prune entries older than 15 minutes to keep memory bounded.
	cutoff := time.Now().Add(-15 * time.Minute)
	for k, ts := range s.sentVoIPCalls {
		if ts.Before(cutoff) {
			delete(s.sentVoIPCalls, k)
		}
	}
	if _, exists := s.sentVoIPCalls[voipDedupKey]; exists {
		s.mu.Unlock()
		return ErrDuplicateVoIPPush
	}
	s.sentVoIPCalls[voipDedupKey] = time.Now()
	s.mu.Unlock()

	if call.SentAtMs == 0 {
		call.SentAtMs = time.Now().UnixMilli()
	}

	if !s.Enabled() || deviceToken == "" {
		s.log.Info("APNs dry-run: skipping live VoIP PushKit dispatch",
			"call_id", call.CallID, "caller", call.CallerNumber, "token_present", deviceToken != "")
		return nil
	}

	// Zero-Knowledge App Store Push Relay mode (no local .p8 required; payload sealed with user's AES-256-GCM key!)
	if !s.DirectEnabled() && s.RelayEnabled() {
		if len(s.cfg.SMSAESKey) != 32 {
			return errors.New("32-byte AES-256-GCM key required to seal VoIP push over Push Relay")
		}
		encVoIP, err := EncryptVoIPPayload(s.cfg.SMSAESKey, call)
		if err != nil {
			return err
		}
		if len(encVoIP) > 3400 && call.SDPOffer != "" {
			slim := call
			slim.SDPOffer = ""
			encVoIP, err = EncryptVoIPPayload(s.cfg.SMSAESKey, slim)
			if err != nil {
				return err
			}
		}
		dedupSum := sha256.Sum256([]byte("voip:" + voipDedupKey))
		return s.doRelayPost(ctx, RelayPushRequest{
			PushType:         "voip",
			DeviceToken:      deviceToken,
			Sandbox:          s.cfg.Sandbox || sandbox,
			DedupID:          hex.EncodeToString(dedupSum[:]),
			EncryptedPayload: encVoIP,
		})
	}

	resolvedBundle := s.resolveBundleID(bundleID)
	topic := resolvedBundle
	if !strings.HasSuffix(topic, ".voip") {
		topic += ".voip"
	}

	var encryptedVoIP string
	if len(s.cfg.SMSAESKey) == 32 {
		encryptedVoIP, _ = EncryptVoIPPayload(s.cfg.SMSAESKey, call)
	}

	apnsMap := map[string]any{
		"aps": map[string]any{
			"content-available": 1,
		},
	}
	if encryptedVoIP != "" {
		// Zero-Knowledge Push Privacy: omit plaintext caller/SDP fields whenever 32-byte AES-256-GCM key is configured!
		apnsMap["encrypted_voip"] = encryptedVoIP
	} else {
		apnsMap["cellbridge_voip"] = call
	}

	bodyBytes, err := json.Marshal(apnsMap)
	if err != nil {
		return err
	}
	// Apple PushKit enforces a strict 4096-byte payload limit (HTTP 413 PayloadTooLarge).
	// If pre-negotiated SDP Offer pushes payload near 4KB, strip SDPOffer from PushKit;
	// iOS receives the full SDP Offer over WebSocket sync.snapshot / rtc.sdp within ~100ms.
	if len(bodyBytes) > 3800 && call.SDPOffer != "" {
		s.log.Info("Stripping oversized SDPOffer from PushKit payload to stay below Apple 4KB limit",
			"call_id", call.CallID, "raw_bytes", len(bodyBytes))
		slimCall := call
		slimCall.SDPOffer = ""
		slimMap := map[string]any{
			"aps": map[string]any{
				"content-available": 1,
			},
		}
		if len(s.cfg.SMSAESKey) == 32 {
			if slimEnc, encErr := EncryptVoIPPayload(s.cfg.SMSAESKey, slimCall); encErr == nil {
				slimMap["encrypted_voip"] = slimEnc
			}
		} else {
			slimMap["cellbridge_voip"] = slimCall
		}
		bodyBytes, err = json.Marshal(slimMap)
		if err != nil {
			return err
		}
	}

	headers := map[string]string{
		"apns-push-type":  "voip",
		"apns-topic":      topic,
		"apns-priority":   "10",
		"apns-expiration": "0", // Never cache expired calls on Apple servers
		"apns-id":         uuid.NewString(),
	}
	return s.doPost(ctx, deviceToken, sandbox, headers, bodyBytes)
}

// SendEncryptedSMSAlert encrypts the SMS body with AES-256-GCM and sends a Time-Sensitive mutable-content APNs alert.
func (s *Sender) SendEncryptedSMSAlert(ctx context.Context, deviceToken, bundleID string, sandbox bool, sms *bridgev1.SmsInbound) error {
	var encryptedB64 string
	if len(s.cfg.SMSAESKey) == 32 {
		enc, err := EncryptSMSPayload(s.cfg.SMSAESKey, sms)
		if err != nil {
			return fmt.Errorf("encrypt sms payload: %w", err)
		}
		encryptedB64 = enc
	}

	if !s.Enabled() || deviceToken == "" {
		s.log.Info("APNs dry-run: skipping live SMS alert push",
			"msg_id", sms.MsgId, "encrypted", encryptedB64 != "", "token_present", deviceToken != "")
		return nil
	}

	if !s.DirectEnabled() && s.RelayEnabled() {
		if encryptedB64 == "" {
			return errors.New("32-byte AES-256-GCM key required to seal SMS push over Push Relay")
		}
		return s.doRelayPost(ctx, RelayPushRequest{
			PushType:         "sms",
			DeviceToken:      deviceToken,
			Sandbox:          s.cfg.Sandbox || sandbox,
			EncryptedPayload: encryptedB64,
		})
	}

	topic := strings.TrimSuffix(s.resolveBundleID(bundleID), ".voip")
	var payload map[string]any
	if encryptedB64 != "" {
		payload = map[string]any{
			"aps": map[string]any{
				"alert": map[string]string{
					"title": "新短信通知",
					"body":  "收到端到端加密短信，点击查看详情",
				},
				"mutable-content":    1,
				"interruption-level": "time-sensitive",
				"sound":              "default",
				"category":           "CELLBRIDGE_OTP_SMS",
			},
			"encrypted_sms": encryptedB64,
		}
	} else {
		payload = map[string]any{
			"aps": map[string]any{
				"alert": map[string]string{
					"title": fmt.Sprintf("[%s] 新短信", nonEmpty(sms.SimLabel, "SIM")),
					"body":  "收到短信通知，点击查看详情",
				},
				"mutable-content":    1,
				"interruption-level": "time-sensitive",
				"sound":              "default",
				"category":           "CELLBRIDGE_OTP_SMS",
			},
			"msg_id":     sms.MsgId,
			"sub_id":     sms.SubId,
			"slot_index": sms.SlotIndex,
			"sim_label":  sms.SimLabel,
		}
	}

	bodyBytes, err := json.Marshal(payload)
	if err != nil {
		return err
	}

	headers := map[string]string{
		"apns-push-type": "alert",
		"apns-topic":     topic,
		"apns-priority":  "10",
		"apns-id":        uuid.NewString(),
	}
	return s.doPost(ctx, deviceToken, sandbox, headers, bodyBytes)
}

// SendSystemAlert sends a Time-Sensitive hardware telemetry alert (e.g., OnePlus 11 battery >= 42°C).
func (s *Sender) SendSystemAlert(ctx context.Context, deviceToken, bundleID string, sandbox bool, alert *bridgev1.SystemAlert) error {
	if !s.Enabled() || deviceToken == "" {
		s.log.Info("APNs dry-run: system alert", "title", alert.Title, "body", alert.Body)
		return nil
	}

	if !s.DirectEnabled() && s.RelayEnabled() {
		if len(s.cfg.SMSAESKey) != 32 {
			return nil
		}
		encAlert, err := EncryptAlertPayload(s.cfg.SMSAESKey, alert)
		if err != nil {
			return err
		}
		return s.doRelayPost(ctx, RelayPushRequest{
			PushType:         "alert",
			DeviceToken:      deviceToken,
			Sandbox:          s.cfg.Sandbox || sandbox,
			EncryptedPayload: encAlert,
		})
	}

	topic := strings.TrimSuffix(s.resolveBundleID(bundleID), ".voip")
	var payload map[string]any
	if len(s.cfg.SMSAESKey) == 32 {
		encAlert, err := EncryptAlertPayload(s.cfg.SMSAESKey, alert)
		if err != nil {
			return err
		}
		payload = map[string]any{
			"aps": map[string]any{
				"alert": map[string]string{
					"title": "网关状态提醒",
					"body":  "收到端到端加密硬件告警",
				},
				"mutable-content":    1,
				"interruption-level": "time-sensitive",
				"sound":              "default",
			},
			"encrypted_alert": encAlert,
		}
	} else {
		payload = map[string]any{
			"aps": map[string]any{
				"alert": map[string]string{
					"title": alert.Title,
					"body":  alert.Body,
				},
				"interruption-level": "time-sensitive",
				"sound":              "default",
			},
			"alert_id": alert.AlertId,
			"severity": alert.Severity,
		}
	}
	bodyBytes, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	headers := map[string]string{
		"apns-push-type": "alert",
		"apns-topic":     topic,
		"apns-priority":  "10",
		"apns-id":        uuid.NewString(),
	}
	return s.doPost(ctx, deviceToken, sandbox, headers, bodyBytes)
}

func (s *Sender) doPost(ctx context.Context, deviceToken string, sandbox bool, headers map[string]string, body []byte) error {
	return s.doPostAttempt(ctx, deviceToken, s.cfg.Sandbox || sandbox, headers, body, true)
}

func (s *Sender) doPostAttempt(ctx context.Context, deviceToken string, useSandbox bool, headers map[string]string, body []byte, allowEnvFallback bool) error {
	jwt, err := s.bearerToken()
	if err != nil {
		return err
	}

	url := fmt.Sprintf("%s/3/device/%s", s.apnsEndpointForEnv(useSandbox), strings.TrimSpace(deviceToken))
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("authorization", "bearer "+jwt)
	req.Header.Set("content-type", "application/json")
	for k, v := range headers {
		req.Header.Set(k, v)
	}

	resp, err := s.httpClient.Do(req)
	if err != nil {
		return fmt.Errorf("apns http2 post: %w", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode == http.StatusOK {
		return nil
	}
	errBody, _ := io.ReadAll(io.LimitReader(resp.Body, 2048))
	trimmed := strings.TrimSpace(string(errBody))
	// When talking to real Apple APNs, a Release build signed with a Development profile (or vice versa)
	// can register the opposite `sandbox` boolean; retry once against the alternate Apple APNs environment.
	if allowEnvFallback && strings.TrimSpace(s.cfg.EndpointOverride) == "" &&
		resp.StatusCode == http.StatusBadRequest && strings.Contains(trimmed, "BadDeviceToken") {
		if retryErr := s.doPostAttempt(ctx, deviceToken, !useSandbox, headers, body, false); retryErr == nil {
			return nil
		}
	}
	if resp.StatusCode == http.StatusGone ||
		(resp.StatusCode == http.StatusBadRequest && (strings.Contains(trimmed, "BadDeviceToken") || strings.Contains(trimmed, "Unregistered"))) {
		return fmt.Errorf("%w: status=%d body=%s", ErrInvalidPushToken, resp.StatusCode, trimmed)
	}
	return fmt.Errorf("apns rejected status=%d body=%s", resp.StatusCode, trimmed)
}

func (s *Sender) doRelayPost(ctx context.Context, payload RelayPushRequest) error {
	base := strings.TrimRight(strings.TrimSpace(s.cfg.RelayEndpoint), "/")
	targetURL := base
	if !strings.HasSuffix(targetURL, "/v1/push") {
		targetURL += "/v1/push"
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		return err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, targetURL, bytes.NewReader(raw))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")

	resp, err := s.relayHTTPClient.Do(req)
	if err != nil {
		return fmt.Errorf("push relay post: %w", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode == http.StatusOK {
		return nil
	}
	errBody, _ := io.ReadAll(io.LimitReader(resp.Body, 1024))
	trimmed := strings.TrimSpace(string(errBody))
	if resp.StatusCode == http.StatusGone {
		return fmt.Errorf("%w: relay 410 %s", ErrInvalidPushToken, trimmed)
	}
	if resp.StatusCode == http.StatusConflict {
		return ErrDuplicateVoIPPush
	}
	return fmt.Errorf("push relay rejected status=%d body=%s", resp.StatusCode, trimmed)
}

func nonEmpty(v, fallback string) string {
	if strings.TrimSpace(v) != "" {
		return v
	}
	return fallback
}
