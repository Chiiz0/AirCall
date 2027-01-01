package signaling

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"

	"github.com/cellbridge/server/internal/push"
	"github.com/cellbridge/server/internal/store"
)

// EnrollConfig configures the zero-ADB / App-Store OTA provisioning endpoint (`POST /api/v1/enroll`).
type EnrollConfig struct {
	Store                  *store.Store
	PublicWSHost           string        // Host:Port or Host used in returned wss:// URLs (inferred from HTTP Host header if empty)
	AltPublicWSHostFunc    func() string // Optional dynamic resolver returning the peered CN/Global node's host:port
	OnStateMutated         func()        // Optional hook notifying cluster peer of redeemed tokens & newly paired devices
	CAPEM                  []byte
	CAKeyPEM               []byte // Enables per-device Android mTLS certificate minting
	FallbackAndroidCertPEM []byte
	FallbackAndroidKeyPEM  []byte
	AndroidTokenSecret     string // Signs per-device Android tokens; never returned to clients
	AndroidMTLSOptional    bool   // Issue a per-device token instead of a client cert (mTLS not enforced on /ws)
	IOSPrivateKey          ed25519.PrivateKey
	FallbackIOSJWT         string
	SMSAESKeyB64           string
	TrustedProxyCIDRs      []string
	Logger                 *slog.Logger
}

// EnrollRequest is posted by the iOS App Store client or GitHub Release Android Gateway APK.
type EnrollRequest struct {
	Code     string `json:"code"`
	Role     string `json:"role"`      // "ios" | "android"
	DeviceID string `json:"device_id"` // e.g. "iphone-a1b2" or "pixel-8-pro"
}

type failBucket struct {
	windowStart time.Time
	fails       int
}

// GenerateEnrollmentCode creates a human-readable 80-bit cryptographic enrollment code (`CB-XXXX-XXXX-XXXX-XXXX`).
func GenerateEnrollmentCode() (string, error) {
	raw := make([]byte, 8)
	if _, err := rand.Read(raw); err != nil {
		return "", err
	}
	h := strings.ToUpper(hex.EncodeToString(raw))
	return fmt.Sprintf("CB-%s-%s-%s-%s", h[0:4], h[4:8], h[8:12], h[12:16]), nil
}

// FormatEnrollmentBanner builds a concise operator pairing card (with built-in UTF-8 QR code) for terminal output & Docker logs.
func FormatEnrollmentBanner(serverHTTPS, code, caFingerprint string, ttl time.Duration, altServerHTTPS ...string) string {
	q := url.Values{}
	q.Set("server", serverHTTPS)
	if len(altServerHTTPS) > 0 && strings.TrimSpace(altServerHTTPS[0]) != "" {
		q.Set("alt_server", strings.TrimSpace(altServerHTTPS[0]))
	}
	q.Set("code", code)
	if caFingerprint != "" {
		q.Set("ca_fp", caFingerprint)
	}
	enrollLink := "cellbridge://enroll?" + q.Encode()

	altLine := ""
	if len(altServerHTTPS) > 0 && strings.TrimSpace(altServerHTTPS[0]) != "" {
		altLine = fmt.Sprintf(" Peer Node (Dual) : %s\n", strings.TrimSpace(altServerHTTPS[0]))
	}

	qrBlock := ""
	if rendered, err := RenderTerminalQR(enrollLink); err == nil && rendered != "" {
		qrBlock = "--------------------------------------------------------------------------------\n" +
			" [Scan QR in CellBridge iOS App -> 设置 -> 扫码一键配对]\n\n" + rendered
	}

	return fmt.Sprintf(`
================================================================================
 CellBridge Self-Hosted Relay — One-Step Device Pairing (Valid %s)
--------------------------------------------------------------------------------
 Server Address   : %s
%s Pairing Code     : %s
 Root CA SHA-256  : %s
--------------------------------------------------------------------------------
 [iPhone App Store] Scan QR below, copy link, or enter Server + Pairing Code:
   %s
 [Android Gateway ] Paste link or enter Server + Pairing Code in CellBridge App
%s================================================================================
`, ttl.Round(time.Minute), serverHTTPS, altLine, code, caFingerprint, enrollLink, qrBlock)
}

// NewEnrollHandler constructs an `http.HandlerFunc` serving `POST /api/v1/enroll`.
func NewEnrollHandler(cfg EnrollConfig) http.HandlerFunc {
	log := cfg.Logger
	if log == nil {
		log = slog.Default()
	}
	caFP, _ := ComputeCertSHA256Hex(cfg.CAPEM)
	trustedNets, _ := push.ParseTrustedProxyNets(cfg.TrustedProxyCIDRs)

	var (
		mu          sync.Mutex
		failByIP    = make(map[string]*failBucket)
		maxFailsMin = 8
		lastPrune   = time.Now()
	)

	isRateLimited := func(ip string) bool {
		mu.Lock()
		defer mu.Unlock()
		now := time.Now()
		b, ok := failByIP[ip]
		if !ok || now.Sub(b.windowStart) >= time.Minute {
			return false
		}
		return b.fails >= maxFailsMin
	}

	recordFailure := func(ip string) {
		mu.Lock()
		defer mu.Unlock()
		now := time.Now()
		if now.Sub(lastPrune) > 2*time.Minute {
			lastPrune = now
			for k, v := range failByIP {
				if now.Sub(v.windowStart) >= 2*time.Minute {
					delete(failByIP, k)
				}
			}
		}
		b, ok := failByIP[ip]
		if !ok || now.Sub(b.windowStart) >= time.Minute {
			failByIP[ip] = &failBucket{windowStart: now, fails: 1}
			return
		}
		b.fails++
	}

	return func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			http.Error(w, `{"error":"method_not_allowed"}`, http.StatusMethodNotAllowed)
			return
		}
		if cfg.Store == nil {
			http.Error(w, `{"error":"enrollment_unavailable"}`, http.StatusServiceUnavailable)
			return
		}

		clientIP := push.ResolveClientIP(r, trustedNets)
		if isRateLimited(clientIP) {
			http.Error(w, `{"error":"too_many_attempts"}`, http.StatusTooManyRequests)
			return
		}

		body, err := io.ReadAll(io.LimitReader(r.Body, 4096))
		if err != nil {
			http.Error(w, `{"error":"bad_request"}`, http.StatusBadRequest)
			return
		}
		var req EnrollRequest
		if err := json.Unmarshal(body, &req); err != nil {
			http.Error(w, `{"error":"invalid_json"}`, http.StatusBadRequest)
			return
		}

		role := strings.ToLower(strings.TrimSpace(req.Role))
		if role != "ios" && role != "android" {
			http.Error(w, `{"error":"invalid_role"}`, http.StatusBadRequest)
			return
		}

		// Each Android gets exactly one credential: a client cert, or a per-device token where mTLS is not enforced.
		canMintCert := len(cfg.CAPEM) > 0 && len(cfg.CAKeyPEM) > 0
		useDeviceToken := cfg.AndroidMTLSOptional || (!canMintCert && len(cfg.FallbackAndroidCertPEM) == 0)
		if role == "android" && useDeviceToken && cfg.AndroidTokenSecret == "" {
			log.Error("Cannot enroll Android: no CA key for mTLS certificates and no --android-token to sign device tokens")
			http.Error(w, `{"error":"android_enrollment_unavailable"}`, http.StatusServiceUnavailable)
			return
		}

		redeemed, err := cfg.Store.RedeemEnrollmentToken(r.Context(), req.Code, role)
		if err != nil || !redeemed {
			recordFailure(clientIP)
			log.Warn("Rejected invalid or expired enrollment token", "ip", clientIP, "role", role)
			http.Error(w, `{"error":"invalid_or_expired_code"}`, http.StatusUnauthorized)
			return
		}

		wsHost := ResolveEnrollWSHost(cfg.PublicWSHost, r.Host)
		altHost := ""
		if cfg.AltPublicWSHostFunc != nil {
			if rawAlt := strings.TrimSpace(cfg.AltPublicWSHostFunc()); rawAlt != "" {
				resolvedAlt := ResolveEnrollWSHost(rawAlt, "")
				if !strings.EqualFold(resolvedAlt, wsHost) {
					altHost = resolvedAlt
				}
			}
		}
		scheme := "wss"
		if r.TLS == nil {
			scheme = "ws"
		}

		devID := sanitizeEnrollDeviceID(req.DeviceID, role)

		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		if role == "ios" {
			jwt := cfg.FallbackIOSJWT
			if len(cfg.IOSPrivateKey) == ed25519.PrivateKeySize {
				if minted, signErr := SignIOSJWT(cfg.IOSPrivateKey, devID, 365*24*time.Hour); signErr == nil {
					jwt = minted
				}
			}
			_ = cfg.Store.RegisterEnrolledDevice(r.Context(), devID, "ios", "ed25519-jwt", HashTokenSHA256Hex(jwt), clientIP)
			if cfg.OnStateMutated != nil {
				cfg.OnStateMutated()
			}
			wssURL := fmt.Sprintf("%s://%s/ws?role=ios&format=json&device_id=%s", scheme, wsHost, url.QueryEscape(devID))
			respPayload := map[string]string{
				"role":        "ios",
				"device_id":   devID,
				"wss_url":     wssURL,
				"ios_jwt":     jwt,
				"sms_aes_b64": cfg.SMSAESKeyB64,
				"ca_pem":      string(cfg.CAPEM),
				"ca_fp":       caFP,
			}
			if altHost != "" {
				respPayload["alt_wss_url"] = fmt.Sprintf("%s://%s/ws?role=ios&format=json&device_id=%s", scheme, altHost, url.QueryEscape(devID))
			}
			_ = json.NewEncoder(w).Encode(respPayload)
			log.Info("Enrolled iOS client via OTA pairing code", "device_id", devID, "ip", clientIP, "ws_host", wsHost, "alt_ws_host", altHost)
			return
		}

		// role == "android": mint a dedicated ECDSA P-256 mTLS client certificate (or device token) for this phone!
		var certPEM, keyPEM []byte
		var deviceToken string
		if useDeviceToken {
			minted, mintErr := MintAndroidDeviceToken(cfg.AndroidTokenSecret, devID)
			if mintErr != nil {
				log.Error("MintAndroidDeviceToken failed", "err", mintErr)
				http.Error(w, `{"error":"internal"}`, http.StatusInternalServerError)
				return
			}
			deviceToken = minted
		} else {
			certPEM, keyPEM = cfg.FallbackAndroidCertPEM, cfg.FallbackAndroidKeyPEM
		}
		if !useDeviceToken && canMintCert {
			if c, k, mintErr := MintAndroidClientCert(cfg.CAPEM, cfg.CAKeyPEM, devID); mintErr == nil {
				certPEM = c
				keyPEM = k
			} else {
				log.Warn("MintAndroidClientCert fallback to static cert", "err", mintErr)
			}
		}
		authMode, credentialFP := "device-token", HashTokenSHA256Hex(deviceToken)
		if !useDeviceToken {
			authMode = "mtls"
			credentialFP, _ = ComputeCertSHA256Hex(certPEM)
		}
		_ = cfg.Store.RegisterEnrolledDevice(r.Context(), devID, "android", authMode, credentialFP, clientIP)
		if cfg.OnStateMutated != nil {
			cfg.OnStateMutated()
		}

		wsURL := fmt.Sprintf("%s://%s/ws?role=android&device_id=%s", scheme, wsHost, url.QueryEscape(devID))
		respPayload := map[string]string{
			"role":            "android",
			"device_id":       devID,
			"ws_url":          wsURL,
			"bearer_token":    deviceToken, // Empty under mTLS, which also clears any token stored by an older pairing
			"ca_pem":          string(cfg.CAPEM),
			"client_cert_pem": string(certPEM),
			"client_key_pem":  string(keyPEM),
			"ca_fp":           caFP,
		}
		if altHost != "" {
			respPayload["alt_ws_url"] = fmt.Sprintf("%s://%s/ws?role=android&device_id=%s", scheme, altHost, url.QueryEscape(devID))
		}
		_ = json.NewEncoder(w).Encode(respPayload)
		log.Info("Enrolled Android gateway via OTA pairing code", "device_id", devID, "ip", clientIP, "ws_host", wsHost, "alt_ws_host", altHost)
	}
}

func sanitizeEnrollDeviceID(raw, role string) string {
	var b strings.Builder
	for _, r := range strings.ToLower(strings.TrimSpace(raw)) {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '-' || r == '_' {
			b.WriteRune(r)
		}
		if b.Len() >= 48 {
			break
		}
	}
	s := strings.Trim(b.String(), "-_")
	if s == "" {
		if role == "ios" {
			return "iphone-enrolled"
		}
		return "android-enrolled"
	}
	return s
}

// ResolveEnrollWSHost picks the advertised WebSocket host:port for /api/v1/enroll responses.
// If configuredHost is empty or loopback ("127.0.0.1" / "localhost") while the client reached the server via a
// non-loopback LAN/WAN IP or domain in requestHost, requestHost is preferred automatically so zero-config Docker works on LAN/WAN.
func ResolveEnrollWSHost(configuredHost, requestHost string) string {
	cfgH := strings.TrimSpace(configuredHost)
	reqH := strings.TrimSpace(requestHost)

	isLoopback := func(hp string) bool {
		if hp == "" {
			return true
		}
		h := hp
		if splitH, _, err := net.SplitHostPort(hp); err == nil {
			h = splitH
		}
		h = strings.Trim(strings.ToLower(h), "[]")
		return h == "127.0.0.1" || h == "localhost" || h == "::1" || h == "0.0.0.0"
	}

	chosen := cfgH
	if isLoopback(cfgH) && !isLoopback(reqH) {
		chosen = reqH
	} else if chosen == "" {
		chosen = reqH
	}
	if chosen == "" {
		chosen = "127.0.0.1:8443"
	}
	if _, _, err := net.SplitHostPort(chosen); err != nil {
		if !strings.HasPrefix(chosen, "[") && strings.Count(chosen, ":") > 1 {
			chosen = "[" + chosen + "]:8443"
		} else if !strings.Contains(chosen, ":") {
			chosen += ":8443"
		}
	}
	return chosen
}
