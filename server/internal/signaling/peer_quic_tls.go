package signaling

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"math/big"
	"net"
	"time"
)

// The peer-node.crt issued by older installs is clientAuth only. Exchange
// short-lived, session-specific public leaves inside the already authenticated
// WSS hello instead of reissuing production keys or trusting arbitrary CAs.
// Only the holder of the current opposite leaf can join this media session.
type peerQUICOffer struct {
	Port int    `json:"port"`
	Cert []byte `json:"cert_der"`
}

const peerMediaName = "peer-audio.cellbridge.invalid"

func peerMediaCertificate(now time.Time) (tls.Certificate, error) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return tls.Certificate{}, err
	}
	leaf := &x509.Certificate{
		SerialNumber: big.NewInt(1), DNSNames: []string{peerMediaName},
		NotBefore: now.Add(-5 * time.Minute), NotAfter: now.AddDate(1, 0, 0),
		KeyUsage:    x509.KeyUsageDigitalSignature,
		ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth, x509.ExtKeyUsageClientAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, leaf, leaf, &key.PublicKey, key)
	if err != nil {
		return tls.Certificate{}, err
	}
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}, nil
}

func peerMediaTLS(local tls.Certificate, offer *peerQUICOffer) (*tls.Config, error) {
	if offer == nil || offer.Port < 1 || offer.Port > 65535 || len(offer.Cert) > 2048 || len(local.Certificate) == 0 {
		return nil, errors.New("invalid QUIC audio offer")
	}
	leaf, err := x509.ParseCertificate(offer.Cert)
	if err != nil || leaf.IsCA || bytes.Equal(local.Certificate[0], offer.Cert) {
		return nil, errors.New("invalid QUIC audio certificate")
	}
	pool := x509.NewCertPool()
	pool.AddCert(leaf)
	return &tls.Config{
		MinVersion: tls.VersionTLS13, NextProtos: []string{"cellbridge-rtp/1"},
		ServerName: peerMediaName, Certificates: []tls.Certificate{local},
		RootCAs: pool, ClientCAs: pool, ClientAuth: tls.RequireAndVerifyClientCert,
		SessionTicketsDisabled: true,
		VerifyConnection: func(s tls.ConnectionState) error {
			if len(s.VerifiedChains) == 0 || len(s.PeerCertificates) != 1 || !leaf.Equal(s.PeerCertificates[0]) {
				return errors.New("QUIC audio peer does not match authenticated WSS session")
			}
			return nil
		},
	}, nil
}

// Only the address of the authenticated TCP peer may be used. Do not let
// advertised DNS names, JSON IPs or proxy headers redirect datagrams.
func authenticatedPeerIP(peer *clusterPeerConn) net.IP {
	c, ok := peer.ws.NetConn().(*tls.Conn)
	if !ok {
		return nil
	}
	st := c.ConnectionState()
	if !st.HandshakeComplete || st.Version != tls.VersionTLS13 || len(st.VerifiedChains) == 0 {
		return nil
	}
	a, ok := c.RemoteAddr().(*net.TCPAddr)
	if !ok {
		return nil
	}
	return a.IP.To4()
}
