package signaling

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/binary"
	"net"
	"sync/atomic"
	"testing"
	"time"

	"github.com/cellbridge/server/internal/media"
)

func testPeerMediaLeaf(t *testing.T) tls.Certificate {
	t.Helper()
	cert, err := peerMediaCertificate(time.Now())
	if err != nil {
		t.Fatal(err)
	}
	return cert
}

func TestPeerQUICSessionBoundCertificate(t *testing.T) {
	local, remote := testPeerMediaLeaf(t), testPeerMediaLeaf(t)
	for _, invalid := range []*peerQUICOffer{nil, {}, {Port: 65536, Cert: remote.Certificate[0]}, {Port: 3480, Cert: []byte("invalid")}, {Port: 3480, Cert: local.Certificate[0]}} {
		if _, err := peerMediaTLS(local, invalid); err == nil {
			t.Fatal("accepted invalid or reflected offer")
		}
	}
	cfg, err := peerMediaTLS(local, &peerQUICOffer{3480, remote.Certificate[0]})
	if err != nil {
		t.Fatal(err)
	}
	if cfg.MinVersion != tls.VersionTLS13 || cfg.ClientAuth != tls.RequireAndVerifyClientCert || !cfg.SessionTicketsDisabled {
		t.Fatal("media handshake must verify a client certificate every session")
	}
	for i, cert := range []tls.Certificate{remote, testPeerMediaLeaf(t)} {
		leaf, err := x509.ParseCertificate(cert.Certificate[0])
		if err != nil {
			t.Fatal(err)
		}
		chains, verifyErr := leaf.Verify(x509.VerifyOptions{Roots: cfg.RootCAs, DNSName: cfg.ServerName})
		if (verifyErr == nil) != (i == 0) {
			t.Fatalf("verify %d: %v", i, verifyErr)
		}
		state := tls.ConnectionState{PeerCertificates: []*x509.Certificate{leaf}}
		if cfg.VerifyConnection(state) == nil {
			t.Fatal("unverified chain accepted")
		}
		state.VerifiedChains = [][]*x509.Certificate{{leaf}}
		if (cfg.VerifyConnection(state) == nil) != (len(chains) > 0) {
			t.Fatal("session pin mismatch")
		}
	}
}

func TestPeerQUICWarmupTimeoutAndCooldown(t *testing.T) {
	now := time.Now()
	var m peerQUICHealth
	for i := 0; i < 3; i++ {
		now = now.Add(peerProbeInterval)
		m.pong(now, 44*time.Millisecond)
		if m.ready(now) != (i == 2) {
			t.Fatalf("warmup at %d: %+v", i, m)
		}
	}
	m.setIdle(true, now)
	now = now.Add(peerIdleInterval)
	if !m.ready(now) {
		t.Fatal("idle interval counted as an outage")
	}
	m.setIdle(false, now)
	if !m.ready(now) || m.ready(now.Add(peerProbeTimeout)) {
		t.Fatal("failed to restore active timeout")
	}
	now = now.Add(peerProbeTimeout)
	m.degrade(now, "timeout")
	for i := 1; i <= 20; i++ {
		now = now.Add(peerProbeInterval)
		m.pong(now, time.Millisecond)
		if m.ready(now) != (i == 20) || m.fallbacks != 1 {
			t.Fatalf("cooldown at %d: %+v", i, m)
		}
	}
}

// Drop UDP in the kernel-facing direction without closing the socket,
// reporting a write error, or touching the reliable control channel.
type silentPacketLoss struct {
	net.PacketConn
	drop atomic.Bool
}

func (p *silentPacketLoss) WriteTo(b []byte, a net.Addr) (int, error) {
	if p.drop.Load() {
		return len(b), nil
	}
	return p.PacketConn.WriteTo(b, a)
}

func testPeerQUICEndpoint(t *testing.T, dialer bool) (*peerQUIC, *silentPacketLoss) {
	t.Helper()
	h, _, _ := newDialTestHub(t, true)
	s, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	socket := &silentPacketLoss{PacketConn: s}
	ctx, cancel := context.WithCancel(context.Background())
	leaf := testPeerMediaLeaf(t)
	p := &clusterPeerConn{closedCh: make(chan struct{}), audio: peerAudioQueue{ready: make(chan struct{}, 1)}}
	q := &peerQUIC{hub: h, peer: p, ctx: ctx, cancel: cancel, done: make(chan struct{}),
		remote: make(chan *peerQUICOffer, 1), audio: peerAudioQueue{ready: make(chan struct{}, 1)},
		local: &peerQUICOffer{Port: s.LocalAddr().(*net.UDPAddr).Port, Cert: leaf.Certificate[0]}}
	p.quic = q
	h.clusterPeer = p
	h.calls["a"] = &activeCall{callID: "a", remoteAndroidLeg: !dialer, remoteIOSLeg: dialer}
	go q.run(socket, leaf, net.IPv4(127, 0, 0, 1), dialer)
	t.Cleanup(q.stop)
	return q, socket
}

func TestPeerQUICSilentLossFallbackAndRecovery(t *testing.T) {
	a, socket := testPeerQUICEndpoint(t, true)
	b, _ := testPeerQUICEndpoint(t, false)
	b.negotiate(a.offer())
	a.negotiate(b.offer())
	bothReady := func() bool { return a.status().ready(time.Now()) && b.status().ready(time.Now()) }
	waitFor(t, "initial QUIC", bothReady)
	socket.drop.Store(true)
	started := time.Now()
	waitFor(t, "bidirectional timeout", func() bool { return a.status().fallbacks > 0 && b.status().fallbacks > 0 })
	if age := time.Since(started); age > time.Second {
		t.Fatalf("slow audio failover: %v", age)
	}
	a.hub.ForwardLocalTrackRTP("a", media.LegAndroid, []byte{1})
	f, ok := a.peer.audio.take(time.Now())
	if !ok || f.data[0] != peerAudioV1 || binary.BigEndian.Uint64(f.data[1:]) != 1 {
		t.Fatal("missing sequenced WSS failover")
	}
	b.hub.handlePeerAudio(b.peer, f.data, false)
	b.hub.handlePeerAudio(b.peer, f.data, true)
	socket.drop.Store(false)
	waitFor(t, "automatic recovery", bothReady)
	a.hub.ForwardLocalTrackRTP("a", media.LegAndroid, []byte{2})
	waitFor(t, "media on restored QUIC", func() bool { return b.hub.peerAudioSnapshot("a").AndroidToIOS.QUICReceived == 1 })
	s := b.hub.peerAudioSnapshot("a")
	if s.AndroidToIOS.Received != 2 || s.AndroidToIOS.Sequence != (peerSequenceStats{Duplicates: 1}) || !s.QUIC {
		t.Fatalf("bad cross-transport receive totals: %+v", s)
	}
	if got := relayQuality("a", s, false, nil); got.GetTransport() != "udp" || got.PacketsLost == nil || got.GetPacketsLost() != 0 {
		t.Fatalf("relay quality %v", got)
	}
	a.hub.ForwardLocalTrackRTP("a", media.LegAndroid, make([]byte, peerDatagramMax))
	f, ok = a.peer.audio.take(time.Now())
	if !ok || binary.BigEndian.Uint64(f.data[1:]) != 3 || !bothReady() {
		t.Fatal("oversized RTP must independently bypass QUIC")
	}
}

func TestPeerQUICRedirectPreservesFreshWSSQueue(t *testing.T) {
	var q peerAudioQueue
	var d peerAudioDirection
	now := time.Now()
	for n := range peerAudioCapacity {
		q.enqueue(peerAudioFrame{[]byte{byte(n)}, now, &d})
	}
	for _, age := range []time.Duration{peerAudioMaxAge, time.Millisecond} {
		d.recordEnqueue(now.Add(-age), false)
		q.redirect(peerAudioFrame{nil, now.Add(-age), &d})
	}
	for n := range peerAudioCapacity {
		f, ok := q.take(now)
		if !ok || len(f.data) != 1 || int(f.data[0]) != n {
			t.Fatalf("missing fresh frame %d", n)
		}
	}
	if s := d.snapshot(); s.Queued != peerAudioCapacity+2 || s.DroppedFull != 1 || s.DroppedExpired != 1 {
		t.Fatalf("incorrect redirect counters: %+v", s)
	}
}

func TestPeerQUICReconnectAfterLongOutage(t *testing.T) {
	a, socket := testPeerQUICEndpoint(t, true)
	b, _ := testPeerQUICEndpoint(t, false)
	b.negotiate(a.offer())
	a.negotiate(b.offer())
	bothReady := func() bool { return a.status().ready(time.Now()) && b.status().ready(time.Now()) }
	waitFor(t, "initial QUIC", bothReady)
	socket.drop.Store(true)
	waitFor(t, "watchdog disconnect", func() bool {
		return a.status().reason == "QUIC disconnected" && b.status().state == "connecting"
	})
	socket.drop.Store(false)
	waitFor(t, "new QUIC connection on the same WSS session", bothReady)
	if a.status().fallbacks != 1 || b.status().fallbacks != 1 {
		t.Fatal("reconnect changed the WSS-session fallback count")
	}
}
