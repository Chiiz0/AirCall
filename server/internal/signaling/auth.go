package signaling

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"math/big"
	"net"
	"net/http"
	"strings"
	"time"

	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
)

// AuthConfig defines credentials for authenticating Android (mTLS or WireGuard PSK) and iOS (Ed25519 JWT).
type AuthConfig struct {
	RequireAndroidMTLS bool
	AndroidSharedToken string // Allowed over WireGuard/Tailscale or alongside mTLS
	IOSPublicKey       ed25519.PublicKey
	IOSSharedToken     string // Optional fallback bootstrap token
}

// AuthenticatedPeer describes a verified WebSocket client.
type AuthenticatedPeer struct {
	Role     bridgev1.DeviceRole
	DeviceID string
	AuthMode string // "mtls", "psk", "ed25519-jwt"
}

type jwtHeader struct {
	Alg string `json:"alg"`
	Typ string `json:"typ"`
}

// IOSJWTClaims represents the Ed25519-signed JWT claims presented by the iOS client.
type IOSJWTClaims struct {
	Sub  string `json:"sub"`  // Device ID (e.g. "iphone-16-pro")
	Role string `json:"role"` // Must be "ios"
	Iat  int64  `json:"iat"`
	Exp  int64  `json:"exp"`
}

// SignIOSJWT mints an EdDSA (Ed25519) signed JWT for the iOS client.
func SignIOSJWT(priv ed25519.PrivateKey, deviceID string, ttl time.Duration) (string, error) {
	if len(priv) != ed25519.PrivateKeySize {
		return "", errors.New("invalid ed25519 private key length")
	}
	now := time.Now()
	hdr, _ := json.Marshal(jwtHeader{Alg: "EdDSA", Typ: "JWT"})
	claims, _ := json.Marshal(IOSJWTClaims{
		Sub:  deviceID,
		Role: "ios",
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

	// 1. Check mTLS client certificate first (preferred for OnePlus 11 PHB110).
	if r.TLS != nil && len(r.TLS.PeerCertificates) > 0 {
		leaf := r.TLS.PeerCertificates[0]
		cn := leaf.Subject.CommonName
		if deviceID == "" {
			deviceID = cn
		}
		if roleParam == "ios" {
			return &AuthenticatedPeer{
				Role:     bridgev1.DeviceRole_DEVICE_ROLE_IOS,
				DeviceID: nonEmptyID(deviceID, "ios-mtls"),
				AuthMode: "mtls",
			}, nil
		}
		return &AuthenticatedPeer{
			Role:     bridgev1.DeviceRole_DEVICE_ROLE_ANDROID,
			DeviceID: nonEmptyID(deviceID, "phb110-mtls"),
			AuthMode: "mtls",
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
		if subtle.ConstantTimeCompare([]byte(bearer), []byte(cfg.AndroidSharedToken)) != 1 {
			return nil, errors.New("invalid android bearer token")
		}
		return &AuthenticatedPeer{
			Role:     bridgev1.DeviceRole_DEVICE_ROLE_ANDROID,
			DeviceID: nonEmptyID(deviceID, "oneplus11-phb110"),
			AuthMode: "psk",
		}, nil
	}

	// 3. iOS role check (Ed25519 JWT primary, optional bootstrap PSK fallback).
	if len(cfg.IOSPublicKey) == ed25519.PublicKeySize && bearer != "" {
		if claims, err := VerifyIOSJWT(cfg.IOSPublicKey, bearer); err == nil {
			if deviceID == "" {
				deviceID = claims.Sub
			}
			return &AuthenticatedPeer{
				Role:     bridgev1.DeviceRole_DEVICE_ROLE_IOS,
				DeviceID: nonEmptyID(deviceID, "iphone-primary"),
				AuthMode: "ed25519-jwt",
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

// MTLSBundle holds PEM-encoded CA, Server TLS 1.3 cert, and Android mTLS client cert.
type MTLSBundle struct {
	CAPEM            []byte
	ServerCertPEM    []byte
	ServerKeyPEM     []byte
	AndroidCertPEM   []byte
	AndroidKeyPEM    []byte
	IOSPublicKeyB64  string
	IOSPrivateKeyB64 string
	IOSJWT           string
	SMSAESKeyB64     string
}

// GenerateSecurityBundle generates a self-contained mTLS PKI, Ed25519 iOS JWT keypair, and AES-256-GCM key.
func GenerateSecurityBundle(hosts []string) (*MTLSBundle, error) {
	caPub, caPriv, err := ed25519.GenerateKey(rand.Reader)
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
	caDER, err := x509.CreateCertificate(rand.Reader, caTmpl, caTmpl, caPub, caPriv)
	if err != nil {
		return nil, err
	}
	caCert, err := x509.ParseCertificate(caDER)
	if err != nil {
		return nil, err
	}

	// Server TLS 1.3 leaf cert
	srvPub, srvPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	srvTmpl := &x509.Certificate{
		SerialNumber: big.NewInt(2),
		Subject:      pkix.Name{CommonName: "cellbridge-server"},
		NotBefore:    now,
		NotAfter:     now.Add(5 * 365 * 24 * time.Hour),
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
	srvDER, err := x509.CreateCertificate(rand.Reader, srvTmpl, caCert, srvPub, caPriv)
	if err != nil {
		return nil, err
	}
	srvKeyBytes, err := x509.MarshalPKCS8PrivateKey(srvPriv)
	if err != nil {
		return nil, err
	}

	// Android (OnePlus 11 PHB110) mTLS client cert
	andPub, andPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	andTmpl := &x509.Certificate{
		SerialNumber: big.NewInt(3),
		Subject:      pkix.Name{CommonName: "oneplus11-phb110", Organization: []string{"CellBridge Android Agent"}},
		NotBefore:    now,
		NotAfter:     now.Add(5 * 365 * 24 * time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageClientAuth},
	}
	andDER, err := x509.CreateCertificate(rand.Reader, andTmpl, caCert, andPub, caPriv)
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

	return &MTLSBundle{
		CAPEM:            pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: caDER}),
		ServerCertPEM:    pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: srvDER}),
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
