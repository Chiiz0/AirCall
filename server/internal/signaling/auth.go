package signaling

import (
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"math/big"
	"net"
	"net/http"
	"os"
	"strings"
	"sync"
	"time"

	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
)

// AuthConfig defines credentials for authenticating Android (mTLS or WireGuard PSK) and iOS (Ed25519 JWT).
type AuthConfig struct {
	RequireAndroidMTLS bool
	// AndroidSharedToken is the signing secret for per-device tokens issued by /api/v1/enroll. It is also accepted
	// verbatim as a manually provisioned PSK, which cannot be revoked per device (only by rotating it).
	// Ignored entirely when RequireAndroidMTLS is set.
	AndroidSharedToken string
	IOSPublicKey       ed25519.PublicKey
	IOSSharedToken     string // Optional fallback bootstrap token
}

// AuthenticatedPeer describes a verified WebSocket client.
type AuthenticatedPeer struct {
	Role            bridgev1.DeviceRole
	DeviceID        string
	VerifiedSubject string // Cryptographically bound CN / JWT Sub (immune to URL query tampering)
	CredentialFP    string // SHA-256 hex digest of client X.509 DER cert or signed JWT
	AuthMode        string // "mtls", "device-token", "psk", "ed25519-jwt"
}

const androidDeviceTokenPrefix = "cbd1"

func androidDeviceTokenMAC(secret, deviceID, nonce string) string {
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte("cellbridge/android-device-token/v1\x00" + deviceID + "\x00" + nonce))
	return hex.EncodeToString(mac.Sum(nil))
}

// MintAndroidDeviceToken issues a bearer token bound to one deviceID for deployments without Android mTLS
// (e.g. --insecure-ws inside WireGuard). The random nonce gives every enrollment its own revocable fingerprint,
// so re-enrolling a revoked device never revives its old token.
func MintAndroidDeviceToken(secret, deviceID string) (string, error) {
	if secret == "" || deviceID == "" || strings.Contains(deviceID, ".") {
		return "", errors.New("android device token requires a signing secret and a dot-free device_id")
	}
	raw := make([]byte, 16)
	if _, err := rand.Read(raw); err != nil {
		return "", err
	}
	nonce := hex.EncodeToString(raw)
	return strings.Join([]string{androidDeviceTokenPrefix, deviceID, nonce, androidDeviceTokenMAC(secret, deviceID, nonce)}, "."), nil
}

// verifyAndroidDeviceToken returns the device_id a token was issued to, or false if it is not a valid device token.
func verifyAndroidDeviceToken(secret, token string) (string, bool) {
	parts := strings.Split(token, ".")
	if secret == "" || len(parts) != 4 || parts[0] != androidDeviceTokenPrefix || parts[1] == "" {
		return "", false
	}
	want := androidDeviceTokenMAC(secret, parts[1], parts[2])
	return parts[1], subtle.ConstantTimeCompare([]byte(parts[3]), []byte(want)) == 1
}

// HashTokenSHA256Hex returns a lowercase SHA-256 hex digest of an opaque token or JWT for revocation tracking.
func HashTokenSHA256Hex(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return ""
	}
	sum := sha256.Sum256([]byte(trimmed))
	return hex.EncodeToString(sum[:])
}

type jwtHeader struct {
	Alg string `json:"alg"`
	Typ string `json:"typ"`
}

// IOSJWTClaims represents the Ed25519-signed JWT claims presented by the iOS client.
type IOSJWTClaims struct {
	Sub  string `json:"sub"`           // Device ID (e.g. "iphone-16-pro")
	Role string `json:"role"`          // Must be "ios"
	Jti  string `json:"jti,omitempty"` // Unique token nonce so re-enrolled JWTs are always distinct
	Iat  int64  `json:"iat"`
	Exp  int64  `json:"exp"`
}

// SignIOSJWT mints an EdDSA (Ed25519) signed JWT for the iOS client.
func SignIOSJWT(priv ed25519.PrivateKey, deviceID string, ttl time.Duration) (string, error) {
	if len(priv) != ed25519.PrivateKeySize {
		return "", errors.New("invalid ed25519 private key length")
	}
	jtiRaw := make([]byte, 12)
	_, _ = rand.Read(jtiRaw)
	now := time.Now()
	hdr, _ := json.Marshal(jwtHeader{Alg: "EdDSA", Typ: "JWT"})
	claims, _ := json.Marshal(IOSJWTClaims{
		Sub:  deviceID,
		Role: "ios",
		Jti:  hex.EncodeToString(jtiRaw),
		Iat:  now.Unix(),
		Exp:  now.Add(ttl).Unix(),
	})

	signingInput := base64.RawURLEncoding.EncodeToString(hdr) + "." +
		base64.RawURLEncoding.EncodeToString(claims)
	sig := ed25519.Sign(priv, []byte(signingInput))
	return signingInput + "." + base64.RawURLEncoding.EncodeToString(sig), nil
}

// VerifyIOSJWT verifies an Ed25519-signed JWT and validates expiration and role.
func VerifyIOSJWT(pub ed25519.PublicKey, token string) (*IOSJWTClaims, error) {
	if len(pub) != ed25519.PublicKeySize {
		return nil, errors.New("ed25519 public key not configured")
	}
	parts := strings.Split(strings.TrimSpace(token), ".")
	if len(parts) != 3 {
		return nil, errors.New("malformed jwt")
	}
	var hdr jwtHeader
	hdrBytes, err := base64.RawURLEncoding.DecodeString(parts[0])
	if err != nil || json.Unmarshal(hdrBytes, &hdr) != nil {
		return nil, errors.New("invalid jwt header")
	}
	if hdr.Alg != "EdDSA" {
		return nil, fmt.Errorf("unexpected jwt alg %q, want EdDSA", hdr.Alg)
	}

	signingInput := parts[0] + "." + parts[1]
	sig, err := base64.RawURLEncoding.DecodeString(parts[2])
	if err != nil || len(sig) != ed25519.SignatureSize {
		return nil, errors.New("invalid ed25519 signature encoding")
	}
	if !ed25519.Verify(pub, []byte(signingInput), sig) {
		return nil, errors.New("ed25519 signature verification failed")
	}

	claimBytes, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return nil, errors.New("invalid jwt claims encoding")
	}
	var claims IOSJWTClaims
	if err := json.Unmarshal(claimBytes, &claims); err != nil {
		return nil, errors.New("invalid jwt claims json")
	}
	if claims.Role != "ios" {
		return nil, fmt.Errorf("jwt role %q is not ios", claims.Role)
	}
	now := time.Now().Unix()
	if claims.Exp > 0 && now > claims.Exp {
		return nil, errors.New("jwt expired")
	}
	if claims.Sub == "" {
		claims.Sub = "ios-primary"
	}
	return &claims, nil
}

// AuthenticateRequest authenticates an incoming HTTP/WebSocket upgrade request.
func AuthenticateRequest(cfg AuthConfig, r *http.Request) (*AuthenticatedPeer, error) {
	roleParam := strings.ToLower(strings.TrimSpace(r.URL.Query().Get("role")))
	deviceID := strings.TrimSpace(r.URL.Query().Get("device_id"))
	bearer := extractBearerToken(r)

	// 1. Check mTLS client certificate first (preferred for Android cellular gateways).
	if r.TLS != nil && len(r.TLS.PeerCertificates) > 0 {
		leaf := r.TLS.PeerCertificates[0]
		leafSum := sha256.Sum256(leaf.Raw)
		certFP := hex.EncodeToString(leafSum[:])
		cn := leaf.Subject.CommonName
		verifiedSub := strings.TrimPrefix(strings.ToLower(strings.TrimSpace(cn)), "android-")
		isAndroidCert := strings.Contains(strings.ToLower(cn), "android") ||
			strings.Contains(strings.ToLower(cn), "phb110") ||
			containsOrg(leaf.Subject.Organization, "android")

		if roleParam == "ios" {
			if isAndroidCert {
				return nil, errors.New("android mTLS client certificate cannot assume ios role")
			}
			if deviceID == "" {
				deviceID = cn
			}
			return &AuthenticatedPeer{
				Role:            bridgev1.DeviceRole_DEVICE_ROLE_IOS,
				DeviceID:        nonEmptyID(deviceID, "ios-mtls"),
				VerifiedSubject: verifiedSub,
				CredentialFP:    certFP,
				AuthMode:        "mtls",
			}, nil
		}
		if !isGenericBootstrapSubject(verifiedSub) {
			// Device-specific mTLS certificate minted via /api/v1/enroll: lock DeviceID strictly to certified CN!
			deviceID = verifiedSub
		} else if deviceID == "" {
			deviceID = verifiedSub
		}
		return &AuthenticatedPeer{
			Role:            bridgev1.DeviceRole_DEVICE_ROLE_ANDROID,
			DeviceID:        nonEmptyID(deviceID, "android-gateway-mtls"),
			VerifiedSubject: verifiedSub,
			CredentialFP:    certFP,
			AuthMode:        "mtls",
		}, nil
	}

	// 2. Android role check.
	if roleParam == "android" {
		if cfg.RequireAndroidMTLS {
			return nil, errors.New("android client certificate (mTLS) required")
		}
		if cfg.AndroidSharedToken == "" {
			return nil, errors.New("android authentication token not configured")
		}
		if subject, ok := verifyAndroidDeviceToken(cfg.AndroidSharedToken, bearer); ok {
			// Lock DeviceID to the token's signed subject; ?device_id= cannot be used to dodge revocation.
			return &AuthenticatedPeer{
				Role:            bridgev1.DeviceRole_DEVICE_ROLE_ANDROID,
				DeviceID:        subject,
				VerifiedSubject: subject,
				CredentialFP:    HashTokenSHA256Hex(bearer),
				AuthMode:        "device-token",
			}, nil
		}
		if subtle.ConstantTimeCompare([]byte(bearer), []byte(cfg.AndroidSharedToken)) != 1 {
			return nil, errors.New("invalid android bearer token")
		}
		return &AuthenticatedPeer{
			Role:     bridgev1.DeviceRole_DEVICE_ROLE_ANDROID,
			DeviceID: nonEmptyID(deviceID, "android-gateway"),
			AuthMode: "psk",
		}, nil
	}

	// 3. iOS role check (Ed25519 JWT primary, optional bootstrap PSK fallback).
	if len(cfg.IOSPublicKey) == ed25519.PublicKeySize && bearer != "" {
		if claims, err := VerifyIOSJWT(cfg.IOSPublicKey, bearer); err == nil {
			if !isGenericBootstrapSubject(claims.Sub) {
				// Per-device enrolled JWT: lock DeviceID strictly to signed Sub claim to prevent cross-device impersonation!
				deviceID = claims.Sub
			} else if deviceID == "" {
				deviceID = claims.Sub
			}
			return &AuthenticatedPeer{
				Role:            bridgev1.DeviceRole_DEVICE_ROLE_IOS,
				DeviceID:        nonEmptyID(deviceID, "iphone-primary"),
				VerifiedSubject: claims.Sub,
				CredentialFP:    HashTokenSHA256Hex(bearer),
				AuthMode:        "ed25519-jwt",
			}, nil
		} else if cfg.IOSSharedToken == "" {
			return nil, fmt.Errorf("ios jwt auth failed: %w", err)
		}
	}

	if cfg.IOSSharedToken != "" && subtle.ConstantTimeCompare([]byte(bearer), []byte(cfg.IOSSharedToken)) == 1 {
		return &AuthenticatedPeer{
			Role:     bridgev1.DeviceRole_DEVICE_ROLE_IOS,
			DeviceID: nonEmptyID(deviceID, "iphone-primary"),
			AuthMode: "psk",
		}, nil
	}

	return nil, errors.New("unauthorized websocket request")
}

func isGenericBootstrapSubject(sub string) bool {
	switch strings.ToLower(strings.TrimSpace(sub)) {
	case "", "iphone-primary", "ios-primary", "cellbridge-android-gateway", "android-gateway", "gateway":
		return true
	default:
		return false
	}
}

func extractBearerToken(r *http.Request) string {
	auth := strings.TrimSpace(r.Header.Get("Authorization"))
	if strings.HasPrefix(strings.ToLower(auth), "bearer ") {
		return strings.TrimSpace(auth[7:])
	}
	if tok := strings.TrimSpace(r.Header.Get("X-Device-Token")); tok != "" {
		return tok
	}
	return strings.TrimSpace(r.URL.Query().Get("token"))
}

func nonEmptyID(v, fallback string) string {
	if v != "" {
		return v
	}
	return fallback
}

func containsOrg(orgs []string, needle string) bool {
	needle = strings.ToLower(needle)
	for _, o := range orgs {
		if strings.Contains(strings.ToLower(o), needle) {
			return true
		}
	}
	return false
}

// MTLSBundle holds PEM-encoded ECDSA P-256 CA, Server TLS 1.3 cert, Android mTLS client cert, and Ed25519 iOS JWT keys.
type MTLSBundle struct {
	CAPEM            []byte
	CAKeyPEM         []byte
	ServerCertPEM    []byte
	ServerKeyPEM     []byte
	AndroidCertPEM   []byte
	AndroidKeyPEM    []byte
	IOSPublicKeyB64  string
	IOSPrivateKeyB64 string
	IOSJWT           string
	SMSAESKeyB64     string
}

// AppleCompliantServerLeafValidity keeps auto-minted TLS 1.3 server leaf certificates <= 45 days so they satisfy
// every phase of Apple Root Program / CA-Browser Forum Ballot SC-081v3 kSecPolicyAppleSSL limits (398d -> 200d in
// 2026 -> 100d in 2027 -> 47d in 2029; iOS 27+ rejects >200d/100d leaves with errSecCertificateValidityPeriodTooLong = -67901).
// Long-running self-hosted servers hot-rotate server.crt automatically from ca.crt + ca.key every 30 days with zero downtime.
const AppleCompliantServerLeafValidity = 45 * 24 * time.Hour

// GenerateSecurityBundle generates a self-contained ECDSA P-256 mTLS PKI (100% compatible with ColorOS Android KeyStore,
// Apple URLSession, and Go TLS 1.3), an Ed25519 iOS JWT keypair, and a 32-byte AES-256-GCM SMS key.
func GenerateSecurityBundle(hosts []string) (*MTLSBundle, error) {
	caPriv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, err
	}
	now := time.Now().Add(-5 * time.Minute)
	caTmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "CellBridge Root CA", Organization: []string{"CellBridge"}},
		NotBefore:             now,
		NotAfter:              now.Add(10 * 365 * 24 * time.Hour),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		BasicConstraintsValid: true,
		IsCA:                  true,
	}
	caDER, err := x509.CreateCertificate(rand.Reader, caTmpl, caTmpl, &caPriv.PublicKey, caPriv)
	if err != nil {
		return nil, err
	}
	caCert, err := x509.ParseCertificate(caDER)
	if err != nil {
		return nil, err
	}
	caKeyBytes, err := x509.MarshalPKCS8PrivateKey(caPriv)
	if err != nil {
		return nil, err
	}

	srvPriv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, err
	}
	srvTmpl := &x509.Certificate{
		SerialNumber: big.NewInt(2),
		Subject:      pkix.Name{CommonName: "cellbridge-server"},
		NotBefore:    now,
		NotAfter:     now.Add(AppleCompliantServerLeafValidity),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	if len(hosts) == 0 {
		hosts = []string{"localhost", "127.0.0.1"}
	}
	for _, h := range hosts {
		if ip := net.ParseIP(h); ip != nil {
			srvTmpl.IPAddresses = append(srvTmpl.IPAddresses, ip)
		} else {
			srvTmpl.DNSNames = append(srvTmpl.DNSNames, h)
		}
	}
	srvDER, err := x509.CreateCertificate(rand.Reader, srvTmpl, caCert, &srvPriv.PublicKey, caPriv)
	if err != nil {
		return nil, err
	}
	srvKeyBytes, err := x509.MarshalPKCS8PrivateKey(srvPriv)
	if err != nil {
		return nil, err
	}

	// Android gateway mTLS client cert (ECDSA P-256 for universal Android PKCS12/Conscrypt compatibility across all OEM ROMs)
	andPriv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, err
	}
	andTmpl := &x509.Certificate{
		SerialNumber: big.NewInt(3),
		Subject:      pkix.Name{CommonName: "cellbridge-android-gateway", Organization: []string{"CellBridge Android Agent"}},
		NotBefore:    now,
		NotAfter:     now.Add(5 * 365 * 24 * time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageClientAuth},
	}
	andDER, err := x509.CreateCertificate(rand.Reader, andTmpl, caCert, &andPriv.PublicKey, caPriv)
	if err != nil {
		return nil, err
	}
	andKeyBytes, err := x509.MarshalPKCS8PrivateKey(andPriv)
	if err != nil {
		return nil, err
	}

	// iOS Ed25519 JWT keypair
	iosPub, iosPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	iosJWT, err := SignIOSJWT(iosPriv, "iphone-primary", 365*24*time.Hour)
	if err != nil {
		return nil, err
	}

	aesKey := make([]byte, 32)
	if _, err := rand.Read(aesKey); err != nil {
		return nil, err
	}

	caPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: caDER})
	srvLeafPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: srvDER})
	srvFullChainPEM := make([]byte, 0, len(srvLeafPEM)+len(caPEM))
	srvFullChainPEM = append(srvFullChainPEM, srvLeafPEM...)
	srvFullChainPEM = append(srvFullChainPEM, caPEM...)

	return &MTLSBundle{
		CAPEM:            caPEM,
		CAKeyPEM:         pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: caKeyBytes}),
		ServerCertPEM:    srvFullChainPEM,
		ServerKeyPEM:     pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: srvKeyBytes}),
		AndroidCertPEM:   pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: andDER}),
		AndroidKeyPEM:    pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: andKeyBytes}),
		IOSPublicKeyB64:  base64.StdEncoding.EncodeToString(iosPub),
		IOSPrivateKeyB64: base64.StdEncoding.EncodeToString(iosPriv),
		IOSJWT:           iosJWT,
		SMSAESKeyB64:     base64.StdEncoding.EncodeToString(aesKey),
	}, nil
}

// BuildServerTLSConfig constructs a strict TLS 1.3 server config with optional mTLS verification.
func BuildServerTLSConfig(certPEM, keyPEM, clientCAPEM []byte, requireClientCert bool) (*tls.Config, error) {
	cert, err := tls.X509KeyPair(certPEM, keyPEM)
	if err != nil {
		return nil, fmt.Errorf("load server x509 keypair: %w", err)
	}
	tlsCfg := &tls.Config{
		MinVersion:   tls.VersionTLS13,
		Certificates: []tls.Certificate{cert},
	}
	if len(clientCAPEM) > 0 {
		pool := x509.NewCertPool()
		if !pool.AppendCertsFromPEM(clientCAPEM) {
			return nil, errors.New("failed to parse client CA PEM")
		}
		tlsCfg.ClientCAs = pool
		if requireClientCert {
			tlsCfg.ClientAuth = tls.RequireAndVerifyClientCert
		} else {
			// VerifyClientCertIfGiven allows Android mTLS and iOS JWT over the same port!
			tlsCfg.ClientAuth = tls.VerifyClientCertIfGiven
		}
	}
	return tlsCfg, nil
}

// ComputeCertSHA256Hex returns the lowercase hex SHA-256 digest of the first PEM certificate's DER bytes.
func ComputeCertSHA256Hex(certPEM []byte) (string, error) {
	block, _ := pem.Decode(certPEM)
	if block == nil || len(block.Bytes) == 0 {
		return "", errors.New("no PEM certificate block found")
	}
	sum := sha256.Sum256(block.Bytes)
	return hex.EncodeToString(sum[:]), nil
}

func parseCASigner(caCertPEM, caKeyPEM []byte) (*x509.Certificate, *ecdsa.PrivateKey, error) {
	caBlock, _ := pem.Decode(caCertPEM)
	if caBlock == nil {
		return nil, nil, errors.New("invalid CA cert PEM")
	}
	caCert, err := x509.ParseCertificate(caBlock.Bytes)
	if err != nil {
		return nil, nil, fmt.Errorf("parse CA cert: %w", err)
	}

	keyBlock, _ := pem.Decode(caKeyPEM)
	if keyBlock == nil {
		return nil, nil, errors.New("invalid CA key PEM")
	}
	parsedKey, err := x509.ParsePKCS8PrivateKey(keyBlock.Bytes)
	if err != nil {
		if ecKey, ecErr := x509.ParseECPrivateKey(keyBlock.Bytes); ecErr == nil {
			parsedKey = ecKey
		} else {
			return nil, nil, fmt.Errorf("parse CA private key: %w", err)
		}
	}
	caSigner, ok := parsedKey.(*ecdsa.PrivateKey)
	if !ok {
		return nil, nil, errors.New("CA private key is not ECDSA")
	}
	return caCert, caSigner, nil
}

// MintServerLeafCert mints a new TLS 1.3 server fullchain certificate (leaf + Root CA) for a cluster node's SANs.
func MintServerLeafCert(caCertPEM, caKeyPEM []byte, hosts []string) (fullChainPEM, keyPEM []byte, err error) {
	caCert, caSigner, err := parseCASigner(caCertPEM, caKeyPEM)
	if err != nil {
		return nil, nil, err
	}
	srvPriv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, nil, err
	}
	serialBytes := make([]byte, 16)
	_, _ = rand.Read(serialBytes)
	serialBytes[0] &= 0x7F
	now := time.Now().Add(-5 * time.Minute)
	srvTmpl := &x509.Certificate{
		SerialNumber: new(big.Int).SetBytes(serialBytes),
		Subject:      pkix.Name{CommonName: "cellbridge-server"},
		NotBefore:    now,
		NotAfter:     now.Add(AppleCompliantServerLeafValidity),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	if len(hosts) == 0 {
		hosts = []string{"localhost", "127.0.0.1"}
	}
	seenHost := make(map[string]bool)
	for _, rawH := range hosts {
		h := strings.TrimSpace(rawH)
		if h == "" || seenHost[h] {
			continue
		}
		seenHost[h] = true
		if ip := net.ParseIP(h); ip != nil {
			srvTmpl.IPAddresses = append(srvTmpl.IPAddresses, ip)
		} else {
			srvTmpl.DNSNames = append(srvTmpl.DNSNames, h)
		}
	}
	srvDER, err := x509.CreateCertificate(rand.Reader, srvTmpl, caCert, &srvPriv.PublicKey, caSigner)
	if err != nil {
		return nil, nil, err
	}
	srvKeyBytes, err := x509.MarshalPKCS8PrivateKey(srvPriv)
	if err != nil {
		return nil, nil, err
	}
	leafPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: srvDER})
	fullChain := make([]byte, 0, len(leafPEM)+len(caCertPEM))
	fullChain = append(fullChain, leafPEM...)
	fullChain = append(fullChain, caCertPEM...)
	return fullChain, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: srvKeyBytes}), nil
}

// NeedsServerLeafRenewal reports whether an existing server.crt leaf certificate is missing required SANs,
// expires within 15 days, or exceeds Apple's SC-081v3 kSecPolicyAppleSSL maximum leaf validity window (<= 46 days).
func NeedsServerLeafRenewal(certPEM []byte, requiredHosts []string) bool {
	block, _ := pem.Decode(certPEM)
	if block == nil || len(block.Bytes) == 0 {
		return true
	}
	leaf, err := x509.ParseCertificate(block.Bytes)
	if err != nil {
		return true
	}
	validitySpan := leaf.NotAfter.Sub(leaf.NotBefore)
	if validitySpan > 46*24*time.Hour {
		return true
	}
	if time.Until(leaf.NotAfter) < 15*24*time.Hour {
		return true
	}
	dnsSet := make(map[string]bool, len(leaf.DNSNames))
	for _, d := range leaf.DNSNames {
		dnsSet[strings.ToLower(strings.TrimSpace(d))] = true
	}
	ipSet := make(map[string]bool, len(leaf.IPAddresses))
	for _, ip := range leaf.IPAddresses {
		ipSet[ip.String()] = true
	}
	for _, rawH := range requiredHosts {
		h := strings.TrimSpace(rawH)
		if h == "" {
			continue
		}
		if ip := net.ParseIP(h); ip != nil {
			if !ipSet[ip.String()] {
				return true
			}
		} else if !dnsSet[strings.ToLower(h)] {
			return true
		}
	}
	return false
}

// MintClusterPeerCert mints a dedicated mTLS certificate exclusively for server-to-server CN <-> Global federation (`/ws/peer`).
func MintClusterPeerCert(caCertPEM, caKeyPEM []byte, nodeID string) (certPEM, keyPEM []byte, err error) {
	caCert, caSigner, err := parseCASigner(caCertPEM, caKeyPEM)
	if err != nil {
		return nil, nil, err
	}
	leafPriv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, nil, err
	}
	serialBytes := make([]byte, 16)
	_, _ = rand.Read(serialBytes)
	serialBytes[0] &= 0x7F
	cleanNode := strings.TrimSpace(nodeID)
	if cleanNode == "" {
		cleanNode = "node"
	}
	now := time.Now().Add(-5 * time.Minute)
	tmpl := &x509.Certificate{
		SerialNumber: new(big.Int).SetBytes(serialBytes),
		Subject: pkix.Name{
			CommonName:   "cellbridge-peer-" + cleanNode,
			Organization: []string{"CellBridge Cluster Peer"},
		},
		NotBefore:   now,
		NotAfter:    now.Add(5 * 365 * 24 * time.Hour),
		KeyUsage:    x509.KeyUsageDigitalSignature,
		ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageClientAuth},
	}
	leafDER, err := x509.CreateCertificate(rand.Reader, tmpl, caCert, &leafPriv.PublicKey, caSigner)
	if err != nil {
		return nil, nil, err
	}
	leafKeyBytes, err := x509.MarshalPKCS8PrivateKey(leafPriv)
	if err != nil {
		return nil, nil, err
	}
	return pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: leafDER}),
		pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: leafKeyBytes}),
		nil
}

// VerifyClusterPeerMTLS enforces strict mTLS authentication for `/ws/peer` federation connections,
// rejecting non-TLS connections and non-cluster-peer client certificates (such as Android device certs).
func VerifyClusterPeerMTLS(r *http.Request) (string, error) {
	if r.TLS == nil || len(r.TLS.PeerCertificates) == 0 || len(r.TLS.VerifiedChains) == 0 {
		return "", errors.New("cluster peer mTLS client certificate required")
	}
	leaf := r.TLS.PeerCertificates[0]
	if !containsOrg(leaf.Subject.Organization, "cellbridge cluster peer") {
		return "", errors.New("certificate is not authorized for CellBridge Cluster Peer role")
	}
	return strings.TrimSpace(leaf.Subject.CommonName), nil
}

// MintAndroidClientCert dynamically signs a per-device ECDSA P-256 mTLS client certificate using the server's Root CA.
func MintAndroidClientCert(caCertPEM, caKeyPEM []byte, deviceID string) (certPEM, keyPEM []byte, err error) {
	caCert, caSigner, err := parseCASigner(caCertPEM, caKeyPEM)
	if err != nil {
		return nil, nil, err
	}

	leafPriv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, nil, err
	}
	serialBytes := make([]byte, 16)
	_, _ = rand.Read(serialBytes)
	serialBytes[0] &= 0x7F
	cn := strings.TrimSpace(deviceID)
	if cn == "" {
		cn = "android-gateway"
	}
	if !strings.Contains(strings.ToLower(cn), "android") {
		cn = "android-" + cn
	}
	now := time.Now().Add(-5 * time.Minute)
	tmpl := &x509.Certificate{
		SerialNumber: new(big.Int).SetBytes(serialBytes),
		Subject:      pkix.Name{CommonName: cn, Organization: []string{"CellBridge Android Agent"}},
		NotBefore:    now,
		NotAfter:     now.Add(5 * 365 * 24 * time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageClientAuth},
	}
	leafDER, err := x509.CreateCertificate(rand.Reader, tmpl, caCert, &leafPriv.PublicKey, caSigner)
	if err != nil {
		return nil, nil, err
	}
	leafKeyBytes, err := x509.MarshalPKCS8PrivateKey(leafPriv)
	if err != nil {
		return nil, nil, err
	}
	return pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: leafDER}),
		pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: leafKeyBytes}),
		nil
}

// BuildDynamicServerTLSConfig constructs a TLS 1.3 server config that automatically hot-reloads
// server leaf certificates from disk whenever certPath/keyPath mtime changes (e.g., ACME/Let's Encrypt renewal).
func BuildDynamicServerTLSConfig(certPath, keyPath, clientCAPath string, requireClientCert bool) (*tls.Config, error) {
	var caBytes []byte
	if clientCAPath != "" {
		b, err := os.ReadFile(clientCAPath)
		if err != nil {
			return nil, fmt.Errorf("read client CA %q: %w", clientCAPath, err)
		}
		caBytes = b
	}

	loadPair := func() (*tls.Certificate, time.Time, time.Time, error) {
		cStat, err := os.Stat(certPath)
		if err != nil {
			return nil, time.Time{}, time.Time{}, err
		}
		kStat, err := os.Stat(keyPath)
		if err != nil {
			return nil, time.Time{}, time.Time{}, err
		}
		pair, err := tls.LoadX509KeyPair(certPath, keyPath)
		if err != nil {
			return nil, time.Time{}, time.Time{}, err
		}
		// Ensure existing leaf-only server.crt files also present the self-hosted Root CA in the TLS handshake chain
		// so iOS QR pairing & Android cellbridge://enroll ca_fp pinning always observe the issuing CA certificate.
		if len(pair.Certificate) == 1 && len(caBytes) > 0 {
			if caBlock, _ := pem.Decode(caBytes); caBlock != nil && len(caBlock.Bytes) > 0 {
				if leaf, err1 := x509.ParseCertificate(pair.Certificate[0]); err1 == nil {
					if caCert, err2 := x509.ParseCertificate(caBlock.Bytes); err2 == nil && leaf.CheckSignatureFrom(caCert) == nil {
						pair.Certificate = append(pair.Certificate, caBlock.Bytes)
					}
				}
			}
		}
		return &pair, cStat.ModTime(), kStat.ModTime(), nil
	}

	initialCert, certMod, keyMod, err := loadPair()
	if err != nil {
		return nil, fmt.Errorf("load initial server x509 keypair: %w", err)
	}

	var (
		mu         sync.RWMutex
		cachedCert = initialCert
		lastCertM  = certMod
		lastKeyM   = keyMod
	)

	tlsCfg := &tls.Config{
		MinVersion: tls.VersionTLS13,
		GetCertificate: func(*tls.ClientHelloInfo) (*tls.Certificate, error) {
			cStat, err1 := os.Stat(certPath)
			kStat, err2 := os.Stat(keyPath)
			mu.RLock()
			unchanged := err1 == nil && err2 == nil && cStat.ModTime().Equal(lastCertM) && kStat.ModTime().Equal(lastKeyM)
			cur := cachedCert
			mu.RUnlock()
			if unchanged || err1 != nil || err2 != nil {
				return cur, nil
			}

			mu.Lock()
			defer mu.Unlock()
			if fresh, cm, km, err := loadPair(); err == nil {
				cachedCert = fresh
				lastCertM = cm
				lastKeyM = km
			}
			return cachedCert, nil
		},
	}

	if len(caBytes) > 0 {
		pool := x509.NewCertPool()
		if !pool.AppendCertsFromPEM(caBytes) {
			return nil, errors.New("failed to parse client CA PEM")
		}
		tlsCfg.ClientCAs = pool
		if requireClientCert {
			tlsCfg.ClientAuth = tls.RequireAndVerifyClientCert
		} else {
			tlsCfg.ClientAuth = tls.VerifyClientCertIfGiven
		}
	}
	return tlsCfg, nil
}
