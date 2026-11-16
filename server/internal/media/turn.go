package media

import (
	"crypto/hmac"
	"crypto/sha1"
	"encoding/base64"
	"errors"
	"fmt"
	"log/slog"
	"net"
	"strconv"
	"strings"
	"time"

	bridgev1 "github.com/cellbridge/server/internal/pb/cellbridge/v1"
	"github.com/pion/logging"
	"github.com/pion/turn/v4"
)

// TURNConfig configures the embedded pion/turn/v4 relay service.
type TURNConfig struct {
	ListenAddr  string // e.g. "0.0.0.0:3478" or "127.0.0.1:0" for tests
	PublicIP    string // Advertised public IPv4/IPv6 of the server (e.g. "203.0.113.10")
	PublicHost  string // Optional DNS hostname advertised in TURN URLs
	Realm       string // Default "cellbridge.internal"
	HMACSecret  string // Shared secret for TURN REST dynamic credentials
	MinPort     uint16 // Default 49152
	MaxPort     uint16 // Default 49252
	CredTTL     time.Duration
	Logger      *slog.Logger
}

// EmbeddedTURN wraps an in-process pion/turn/v4 server with dynamic HMAC-SHA1 REST credentials.
type EmbeddedTURN struct {
	cfg        TURNConfig
	server     *turn.Server
	packetConn net.PacketConn
	boundPort  int
	log        *slog.Logger
}

// StartEmbeddedTURN binds the UDP listener and launches the embedded TURN relay server.
func StartEmbeddedTURN(cfg TURNConfig) (*EmbeddedTURN, error) {
	if cfg.ListenAddr == "" {
		cfg.ListenAddr = "0.0.0.0:3478"
	}
	if cfg.Realm == "" {
		cfg.Realm = "cellbridge.local"
	}
	if cfg.HMACSecret == "" {
		return nil, errors.New("TURN HMACSecret is required")
	}
	if cfg.MinPort == 0 {
		cfg.MinPort = 49152
	}
	if cfg.MaxPort == 0 || cfg.MaxPort < cfg.MinPort {
		cfg.MaxPort = cfg.MinPort + 100
	}
	if cfg.CredTTL <= 0 {
		cfg.CredTTL = 12 * time.Hour
	}
	if cfg.PublicIP == "" {
		cfg.PublicIP = "127.0.0.1"
	}
	log := cfg.Logger
	if log == nil {
		log = slog.Default()
	}

	relayIP := net.ParseIP(cfg.PublicIP)
	if relayIP == nil {
		return nil, fmt.Errorf("invalid TURN PublicIP %q", cfg.PublicIP)
	}

	udpConn, err := net.ListenPacket("udp4", cfg.ListenAddr)
	if err != nil {
		return nil, fmt.Errorf("listen turn udp %q: %w", cfg.ListenAddr, err)
	}
	udpAddr, _ := udpConn.LocalAddr().(*net.UDPAddr)
	boundPort := 3478
	if udpAddr != nil {
		boundPort = udpAddr.Port
	}

	bindAddr := "0.0.0.0"
	if udpAddr != nil && udpAddr.IP != nil && !udpAddr.IP.IsUnspecified() {
		bindAddr = udpAddr.IP.String()
	}

	t := &EmbeddedTURN{
		cfg:        cfg,
		packetConn: udpConn,
		boundPort:  boundPort,
		log:        log,
	}

	srv, err := turn.NewServer(turn.ServerConfig{
		Realm:         cfg.Realm,
		LoggerFactory: logging.NewDefaultLoggerFactory(),
		AuthHandler:   t.authenticate,
		PacketConnConfigs: []turn.PacketConnConfig{
			{
				PacketConn: udpConn,
				RelayAddressGenerator: &turn.RelayAddressGeneratorPortRange{
					RelayAddress: relayIP,
					Address:      bindAddr,
					MinPort:      cfg.MinPort,
					MaxPort:      cfg.MaxPort,
				},
			},
		},
	})
	if err != nil {
		_ = udpConn.Close()
		return nil, fmt.Errorf("create pion/turn server: %w", err)
	}
	t.server = srv

	log.Info("Embedded pion/turn/v4 server started",
		"listen", udpConn.LocalAddr().String(),
		"public_ip", cfg.PublicIP,
		"relay_ports", fmt.Sprintf("%d-%d", cfg.MinPort, cfg.MaxPort))
	return t, nil
}

// BoundPort returns the actual UDP port the TURN server is listening on.
func (t *EmbeddedTURN) BoundPort() int {
	return t.boundPort
}

// Close shuts down the TURN server and closes its UDP socket.
func (t *EmbeddedTURN) Close() error {
	var err error
	if t.server != nil {
		err = t.server.Close()
	}
	if t.packetConn != nil {
		_ = t.packetConn.Close()
	}
	return err
}

// IssueCredentials generates short-lived TURN REST API HMAC-SHA1 credentials (coturn/RFC standard).
func (t *EmbeddedTURN) IssueCredentials(deviceID string) *bridgev1.TurnCredentials {
	if deviceID == "" {
		deviceID = "peer"
	}
	expUnix := time.Now().Add(t.cfg.CredTTL).Unix()
	username := fmt.Sprintf("%d:%s", expUnix, deviceID)
	password := computeTURNHMAC(t.cfg.HMACSecret, username)

	host := t.cfg.PublicHost
	if host == "" {
		host = t.cfg.PublicIP
	}

	return &bridgev1.TurnCredentials{
		Urls: []string{
			fmt.Sprintf("stun:%s:%d", host, t.boundPort),
			fmt.Sprintf("turn:%s:%d?transport=udp", host, t.boundPort),
		},
		Username:   username,
		Credential: password,
		TtlSeconds: int64(t.cfg.CredTTL.Seconds()),
	}
}

// ValidateCredentials verifies whether username/credential are valid and unexpired.
func (t *EmbeddedTURN) ValidateCredentials(username, credential string) bool {
	parts := strings.SplitN(username, ":", 2)
	if len(parts) != 2 {
		return false
	}
	expUnix, err := strconv.ParseInt(parts[0], 10, 64)
	if err != nil || time.Now().Unix() > expUnix {
		return false
	}
	expected := computeTURNHMAC(t.cfg.HMACSecret, username)
	return hmac.Equal([]byte(expected), []byte(credential))
}

func (t *EmbeddedTURN) authenticate(username, realm string, srcAddr net.Addr) ([]byte, bool) {
	parts := strings.SplitN(username, ":", 2)
	if len(parts) != 2 {
		return nil, false
	}
	expUnix, err := strconv.ParseInt(parts[0], 10, 64)
	if err != nil || time.Now().Unix() > expUnix {
		return nil, false
	}
	expectedPassword := computeTURNHMAC(t.cfg.HMACSecret, username)
	return turn.GenerateAuthKey(username, realm, expectedPassword), true
}

func computeTURNHMAC(secret, username string) string {
	mac := hmac.New(sha1.New, []byte(secret))
	_, _ = mac.Write([]byte(username))
	return base64.StdEncoding.EncodeToString(mac.Sum(nil))
}
