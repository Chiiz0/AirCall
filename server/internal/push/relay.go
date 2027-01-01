package push

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
)

// RelayPushRequest is the zero-knowledge blind push envelope sent by a user's self-hosted
// `cellbridge-server` to the official App Store Push Relay Gateway (`cellbridge-server push-relay`).
// All sensitive call/SMS/alert metadata resides strictly inside AES-256-GCM ciphertext (`EncryptedPayload`).
type RelayPushRequest struct {
	PushType         string `json:"push_type"`         // "voip" | "sms" | "alert"
	DeviceToken      string `json:"device_token"`      // Hex APNs / PushKit token
	Sandbox          bool   `json:"sandbox,omitempty"` // True for TestFlight/Xcode builds if relay allows
	DedupID          string `json:"dedup_id"`          // Required for "voip" (SHA-256 of call_id)
	EncryptedPayload string `json:"encrypted_payload"` // Base64 AES-256-GCM sealed box
}

// RelayServerConfig configures the stateless App Store Push Relay Gateway.
type RelayServerConfig struct {
	APNs              Config
	AllowedBundleID   string   // Locked App Store Bundle ID, e.g. "com.cellbridge.ios"
	PerIPPerMin       int      // Default 60 pushes/min per source IP
	PerTokenPerMin    int      // Default 20 pushes/min per device token
	TrustedProxyCIDRs []string // Optional reverse-proxy IPs/CIDRs (loopback 127.0.0.0/8 & ::1/128 trusted automatically)
	Logger            *slog.Logger
}

type windowCounter struct {
	windowStart time.Time
	count       int
}

// RelayServer is a stateless, zero-database, zero-knowledge APNs & PushKit proxy enabling
// self-hosted `cellbridge-server` deployments to wake the official Apple App Store iOS client
// without exposing caller numbers, OTP SMS content, or requiring users to own an Apple Developer account.
type RelayServer struct {
	sender         *Sender
	bundleID       string
	perIPMax       int
	perTokenMax    int
	trustedNets    []*net.IPNet
	log            *slog.Logger
	mu             sync.Mutex
	ipCounters     map[string]*windowCounter
	tokenCounters  map[string]*windowCounter
	seenVoIPDedup  map[string]time.Time
	lastPruneCheck time.Time
}

// NewRelayServer creates a new stateless App Store Push Relay Gateway.
func NewRelayServer(cfg RelayServerConfig) (*RelayServer, error) {
	bundle := strings.TrimSpace(cfg.AllowedBundleID)
	if bundle == "" {
		bundle = strings.TrimSpace(cfg.APNs.DefaultBundleID)
	}
	if bundle == "" {
		bundle = "com.cellbridge.ios"
	}
	cfg.APNs.DefaultBundleID = bundle
	sender, err := NewSender(cfg.APNs)
	if err != nil {
		return nil, err
	}
	if !sender.DirectEnabled() {
		return nil, errors.New("push-relay requires a valid Apple .p8 key, --apns-key-id, and --apns-team-id")
	}
	perIP := cfg.PerIPPerMin
	if perIP <= 0 {
		perIP = 60
	}
	perTok := cfg.PerTokenPerMin
	if perTok <= 0 {
		perTok = 20
	}
	log := cfg.Logger
	if log == nil {
		log = slog.Default()
	}

	trustedNets, err := ParseTrustedProxyNets(cfg.TrustedProxyCIDRs)
	if err != nil {
		return nil, err
	}

	return &RelayServer{
		sender:         sender,
		bundleID:       bundle,
		perIPMax:       perIP,
		perTokenMax:    perTok,
		trustedNets:    trustedNets,
		log:            log,
		ipCounters:     make(map[string]*windowCounter),
		tokenCounters:  make(map[string]*windowCounter),
		seenVoIPDedup:  make(map[string]time.Time),
		lastPruneCheck: time.Now(),
	}, nil
}

// Handler returns an http.Handler exposing `POST /v1/push` and `GET /healthz`.
func (rs *RelayServer) Handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"status":    "ok",
			"mode":      "zero-knowledge-push-relay",
			"bundle_id": rs.bundleID,
		})
	})
	mux.HandleFunc("/v1/push", rs.handlePush)
	return mux
}

func (rs *RelayServer) handlePush(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, `{"error":"method_not_allowed"}`, http.StatusMethodNotAllowed)
		return
	}

	rawBody, err := io.ReadAll(io.LimitReader(r.Body, 8192))
	if err != nil {
		http.Error(w, `{"error":"bad_body"}`, http.StatusBadRequest)
		return
	}
	var req RelayPushRequest
	if err := json.Unmarshal(rawBody, &req); err != nil {
		http.Error(w, `{"error":"invalid_json"}`, http.StatusBadRequest)
		return
	}

	token := strings.TrimSpace(req.DeviceToken)
	enc := strings.TrimSpace(req.EncryptedPayload)
	if !isHexToken(token) || enc == "" || len(enc) > 5200 {
		http.Error(w, `{"error":"invalid_token_or_missing_ciphertext"}`, http.StatusBadRequest)
		return
	}

	clientIP := ResolveClientIP(r, rs.trustedNets)
	tokenHash := hashIdentifier(token)
	if !rs.checkRateLimitAndDedup(clientIP, tokenHash, req.PushType, req.DedupID) {
		if req.PushType == "voip" && req.DedupID != "" && rs.isDuplicateVoIP(req.DedupID) {
			http.Error(w, `{"error":"duplicate_voip_push"}`, http.StatusConflict)
			return
		}
		http.Error(w, `{"error":"rate_limited"}`, http.StatusTooManyRequests)
		return
	}

	var (
		headers   map[string]string
		apnsBytes []byte
	)

	switch req.PushType {
	case "voip":
		if strings.TrimSpace(req.DedupID) == "" {
			http.Error(w, `{"error":"missing_voip_dedup_id"}`, http.StatusBadRequest)
			return
		}
		apnsBytes, _ = json.Marshal(map[string]any{
			"aps": map[string]any{
				"content-available": 1,
			},
			"encrypted_voip": enc,
		})
		if len(apnsBytes) >= 4096 {
			http.Error(w, `{"error":"voip_payload_too_large"}`, http.StatusRequestEntityTooLarge)
			return
		}
		headers = map[string]string{
			"apns-push-type":  "voip",
			"apns-topic":      rs.bundleID + ".voip",
			"apns-priority":   "10",
			"apns-expiration": "0",
			"apns-id":         uuid.NewString(),
		}

	case "sms":
		apnsBytes, _ = json.Marshal(map[string]any{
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
			"encrypted_sms": enc,
		})
		headers = map[string]string{
			"apns-push-type": "alert",
			"apns-topic":     rs.bundleID,
			"apns-priority":  "10",
			"apns-id":        uuid.NewString(),
		}

	case "alert":
		apnsBytes, _ = json.Marshal(map[string]any{
			"aps": map[string]any{
				"alert": map[string]string{
					"title": "网关状态提醒",
					"body":  "收到端到端加密硬件告警",
				},
				"mutable-content":    1,
				"interruption-level": "time-sensitive",
				"sound":              "default",
			},
			"encrypted_alert": enc,
		})
		headers = map[string]string{
			"apns-push-type": "alert",
			"apns-topic":     rs.bundleID,
			"apns-priority":  "10",
			"apns-id":        uuid.NewString(),
		}

	default:
		http.Error(w, `{"error":"unsupported_push_type"}`, http.StatusBadRequest)
		return
	}

	if err := rs.sender.doPost(r.Context(), token, req.Sandbox, headers, apnsBytes); err != nil {
		if errors.Is(err, ErrInvalidPushToken) {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusGone)
			_, _ = w.Write([]byte(`{"error":"invalid_token"}`))
			return
		}
		http.Error(w, `{"error":"apns_upstream_error"}`, http.StatusBadGateway)
		return
	}

	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write([]byte(`{"status":"sent"}`))
}

func (rs *RelayServer) isDuplicateVoIP(dedupID string) bool {
	rs.mu.Lock()
	defer rs.mu.Unlock()
	_, ok := rs.seenVoIPDedup[dedupID]
	return ok
}

func (rs *RelayServer) checkRateLimitAndDedup(ip, tokenHash, pushType, dedupID string) bool {
	rs.mu.Lock()
	defer rs.mu.Unlock()

	now := time.Now()
	if now.Sub(rs.lastPruneCheck) > 2*time.Minute {
		rs.lastPruneCheck = now
		for k, v := range rs.ipCounters {
			if now.Sub(v.windowStart) > 2*time.Minute {
				delete(rs.ipCounters, k)
			}
		}
		for k, v := range rs.tokenCounters {
			if now.Sub(v.windowStart) > 2*time.Minute {
				delete(rs.tokenCounters, k)
			}
		}
		for k, ts := range rs.seenVoIPDedup {
			if now.Sub(ts) > 15*time.Minute {
				delete(rs.seenVoIPDedup, k)
			}
		}
	}

	if pushType == "voip" && dedupID != "" {
		if _, exists := rs.seenVoIPDedup[dedupID]; exists {
			return false
		}
	}

	if !allowCounter(rs.ipCounters, ip, now, rs.perIPMax) {
		return false
	}
	if !allowCounter(rs.tokenCounters, tokenHash, now, rs.perTokenMax) {
		return false
	}

	if pushType == "voip" && dedupID != "" {
		rs.seenVoIPDedup[dedupID] = now
	}
	return true
}

func allowCounter(m map[string]*windowCounter, key string, now time.Time, limit int) bool {
	wc, ok := m[key]
	if !ok || now.Sub(wc.windowStart) >= time.Minute {
		m[key] = &windowCounter{windowStart: now, count: 1}
		return true
	}
	if wc.count >= limit {
		return false
	}
	wc.count++
	return true
}

func isHexToken(s string) bool {
	if len(s) < 16 || len(s) > 256 || len(s)%2 != 0 {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) {
			return false
		}
	}
	return true
}

// ParseTrustedProxyNets parses optional trusted reverse-proxy IPs or CIDRs and always includes loopback (127.0.0.0/8, ::1/128).
func ParseTrustedProxyNets(specs []string) ([]*net.IPNet, error) {
	defaults := []string{"127.0.0.0/8", "::1/128"}
	out := make([]*net.IPNet, 0, len(defaults)+len(specs))
	for _, d := range defaults {
		_, n, _ := net.ParseCIDR(d)
		out = append(out, n)
	}
	for _, raw := range specs {
		for _, item := range strings.Split(raw, ",") {
			s := strings.TrimSpace(item)
			if s == "" {
				continue
			}
			if strings.Contains(s, "/") {
				_, n, err := net.ParseCIDR(s)
				if err != nil {
					return nil, err
				}
				out = append(out, n)
				continue
			}
			ip := net.ParseIP(s)
			if ip == nil {
				return nil, errors.New("invalid trusted proxy IP or CIDR: " + s)
			}
			bits := 128
			if ip4 := ip.To4(); ip4 != nil {
				ip = ip4
				bits = 32
			}
			out = append(out, &net.IPNet{IP: ip, Mask: net.CIDRMask(bits, bits)})
		}
	}
	return out, nil
}

func isTrustedProxy(ip net.IP, trustedNets []*net.IPNet) bool {
	if ip == nil {
		return false
	}
	if ip.IsLoopback() {
		return true
	}
	for _, n := range trustedNets {
		if n.Contains(ip) {
			return true
		}
	}
	return false
}

// ResolveClientIP extracts the real source IP safely: forwarded headers (X-Forwarded-For right-to-left,
// CF-Connecting-IP, X-Real-IP) are honored ONLY when r.RemoteAddr belongs to a trusted proxy CIDR.
func ResolveClientIP(r *http.Request, trustedNets []*net.IPNet) string {
	remoteHost := r.RemoteAddr
	if h, _, err := net.SplitHostPort(r.RemoteAddr); err == nil && h != "" {
		remoteHost = h
	}
	remoteHost = strings.Trim(remoteHost, "[]")
	remoteIP := net.ParseIP(remoteHost)
	if remoteIP == nil {
		return remoteHost
	}
	if !isTrustedProxy(remoteIP, trustedNets) {
		return remoteIP.String()
	}

	if xff := strings.TrimSpace(r.Header.Get("X-Forwarded-For")); xff != "" {
		hops := strings.Split(xff, ",")
		for i := len(hops) - 1; i >= 0; i-- {
			cand := net.ParseIP(strings.Trim(strings.TrimSpace(hops[i]), "[]"))
			if cand != nil && !isTrustedProxy(cand, trustedNets) {
				return cand.String()
			}
		}
	}
	for _, hdr := range []string{"CF-Connecting-IP", "X-Real-IP"} {
		if v := strings.TrimSpace(r.Header.Get(hdr)); v != "" {
			if cand := net.ParseIP(strings.Trim(v, "[]")); cand != nil {
				return cand.String()
			}
		}
	}
	return remoteIP.String()
}

func hashIdentifier(s string) string {
	sum := sha256.Sum256([]byte(s))
	return hex.EncodeToString(sum[:16])
}
