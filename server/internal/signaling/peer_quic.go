package signaling

import (
	"context"
	"crypto/tls"
	"encoding/binary"
	"errors"
	"net"
	"sync"
	"sync/atomic"
	"time"

	"github.com/quic-go/quic-go"
)

const (
	peerDatagramMax   = 1100 // fits even the minimum 1200-byte QUIC packet
	peerProbeSize     = 192  // similar to an Opus RTP frame plus the call ID
	peerProbeInterval = 100 * time.Millisecond
	peerProbeTimeout  = 3 * peerProbeInterval
	peerIdleInterval  = time.Second
	peerIdleProbeSize = 9 // type and probe number only
	peerProbePing     = 'P'
	peerProbePong     = 'A'
	peerAudioV1       = 'V'
)

// One QUIC transport belongs to exactly one authenticated WSS session. It
// cannot outlive that session or take over control, sync or push traffic.
type peerQUIC struct {
	hub        *Hub
	peer       *clusterPeerConn
	local      *peerQUICOffer
	ctx        context.Context
	cancel     context.CancelFunc
	done       chan struct{}
	remote     chan *peerQUICOffer
	negotiated atomic.Bool
	audio      peerAudioQueue
	mu         sync.Mutex
	health     peerQUICHealth
	metrics    peerQUICMetrics
	probes     [8]peerProbe
	lastAck    uint64
}

type peerQUICHealth struct {
	state                    string
	rtt                      time.Duration
	lastGood                 time.Time
	idle                     bool
	activated                time.Time
	cooldown                 time.Time
	good                     int
	fallbacks                uint64
	probeSent, probeReceived uint64
	packetLoss               uint64
	reason                   string
}

func (m peerQUICHealth) ready(now time.Time) bool {
	return m.state == "ready" && !m.timedOut(now)
}

func (m peerQUICHealth) timedOut(now time.Time) bool {
	if m.idle && m.state == "ready" {
		return now.Sub(m.lastGood) >= 2*peerIdleInterval+peerProbeTimeout
	}
	return now.Sub(m.lastGood) >= peerProbeTimeout && now.Sub(m.activated) >= peerProbeTimeout
}

// A call begins with a fresh burst of probes. Give these one active
// timeout to return even if the last idle sample is already 1s old.
func (m *peerQUICHealth) setIdle(idle bool, now time.Time) {
	if m.idle && !idle && m.ready(now) {
		m.activated = now
	}
	m.idle = idle
}

func (m *peerQUICHealth) degrade(now time.Time, reason string) {
	if m.state == "ready" {
		m.fallbacks++
		m.cooldown = now.Add(2 * time.Second)
	}
	m.state = "degraded"
	m.good = 0
	m.reason = reason
}

func (m *peerQUICHealth) pong(now time.Time, rtt time.Duration) {
	m.rtt = rtt
	m.probeReceived++
	if rtt > 150*time.Millisecond {
		m.good = 0
		return
	}
	if !m.lastGood.IsZero() && m.timedOut(now) {
		m.degrade(now, "probe timeout")
	}
	m.lastGood = now
	m.good++
	if m.good >= 3 && !now.Before(m.cooldown) {
		m.state = "ready"
		m.reason = ""
	}
}

func (q *peerQUIC) offer() *peerQUICOffer {
	if q == nil {
		return nil
	}
	return q.local
}

func (q *peerQUIC) status() peerQUICHealth {
	if q == nil {
		return peerQUICHealth{state: "disabled"}
	}
	q.mu.Lock()
	defer q.mu.Unlock()
	return q.health
}

func (q *peerQUIC) addStatus(status map[string]any) {
	m := q.status()
	status["peer_audio_transport"] = "wss"
	if m.ready(time.Now()) {
		status["peer_audio_transport"] = "quic"
	}
	status["peer_quic_state"] = m.state
	status["peer_quic_fallbacks"] = m.fallbacks
	status["peer_quic_probes_sent"] = m.probeSent
	status["peer_quic_probes_received"] = m.probeReceived
	status["peer_quic_packets_lost"] = m.packetLoss
	if m.reason != "" {
		status["peer_quic_reason"] = m.reason
	}
	if m.rtt > 0 && !m.timedOut(time.Now()) {
		status["peer_quic_rtt_ms"] = max(1, m.rtt.Round(time.Millisecond).Milliseconds())
	}
}

func (q *peerQUIC) stop() {
	if q != nil && q.cancel != nil {
		q.cancel()
		<-q.done
	}
}

func (q *peerQUIC) negotiate(o *peerQUICOffer) {
	if q.remote != nil {
		select {
		case q.remote <- o:
		case <-q.ctx.Done():
		}
	}
}

func (h *Hub) newPeerQUIC(p *clusterPeerConn, dialer bool) *peerQUIC {
	listen := h.cfg.Cluster.PeerQUICListen
	if listen == "" {
		return nil
	}
	disabled := func(reason string) *peerQUIC {
		h.log.Warn("Peer audio staying on WSS", "reason", reason)
		return &peerQUIC{health: peerQUICHealth{state: "unavailable", reason: reason}}
	}
	ip := authenticatedPeerIP(p)
	if ip == nil {
		return disabled("verified IPv4 WSS required")
	}
	leaf, err := peerMediaCertificate(time.Now())
	if err != nil {
		return disabled("media certificate unavailable")
	}
	socket, err := net.ListenPacket("udp4", listen)
	if err != nil {
		return disabled("UDP bind failed")
	}
	ctx, cancel := context.WithCancel(context.Background())
	q := &peerQUIC{hub: h, peer: p, ctx: ctx, cancel: cancel, done: make(chan struct{}),
		remote: make(chan *peerQUICOffer, 1),
		health: peerQUICHealth{state: "negotiating"},
		audio:  peerAudioQueue{ready: make(chan struct{}, 1)},
		local:  &peerQUICOffer{Port: socket.LocalAddr().(*net.UDPAddr).Port, Cert: leaf.Certificate[0]}}
	go q.run(socket, leaf, ip, dialer)
	return q
}

func (q *peerQUIC) run(socket net.PacketConn, leaf tls.Certificate, ip net.IP, dialer bool) {
	defer close(q.done)
	defer socket.Close()
	var offer *peerQUICOffer
	select {
	case <-q.ctx.Done():
		return
	case offer = <-q.remote:
	}
	config, err := peerMediaTLS(leaf, offer)
	if err != nil {
		q.mu.Lock()
		q.health.state = "unsupported"
		q.health.reason = "no compatible QUIC offer"
		q.mu.Unlock()
		return
	}
	q.negotiated.Store(true)
	transport := &quic.Transport{Conn: socket}
	defer transport.Close()
	target := &net.UDPAddr{IP: ip, Port: offer.Port}
	qc := &quic.Config{EnableDatagrams: true, MaxIncomingStreams: -1, MaxIncomingUniStreams: -1,
		HandshakeIdleTimeout: 3 * time.Second, MaxIdleTimeout: 4 * time.Second}
	var listener *quic.Listener
	if !dialer {
		qc.GetConfigForClient = func(info *quic.ClientInfo) (*quic.Config, error) {
			if info.RemoteAddr.String() != target.String() {
				return nil, errors.New("unexpected peer address")
			}
			return qc, nil
		}
		listener, err = transport.Listen(config, qc)
		if err != nil {
			q.unavailable("QUIC listen failed")
			return
		}
		defer listener.Close()
	}
	backoff := time.Second
	for q.ctx.Err() == nil {
		q.mu.Lock()
		q.health.state = "connecting"
		q.mu.Unlock()
		var c *quic.Conn
		if dialer {
			c, err = transport.Dial(q.ctx, target, config, qc)
		} else {
			c, err = listener.Accept(q.ctx)
		}
		if err != nil {
			q.unavailable("QUIC connection failed")
		} else if c.ConnectionState().SupportsDatagrams.Remote && c.RemoteAddr().String() == target.String() {
			backoff = time.Second
			q.session(c)
		} else {
			q.unavailable("QUIC media session rejected")
			c.CloseWithError(1, "media session rejected")
		}
		if q.ctx.Err() != nil {
			return
		}
		if dialer {
			select {
			case <-q.ctx.Done():
				return
			case <-time.After(backoff):
			}
			backoff = min(15*time.Second, 2*backoff)
		} else if err != nil {
			return
		}
	}
}

func (q *peerQUIC) unavailable(reason string) {
	q.mu.Lock()
	q.health.degrade(time.Now(), reason)
	q.mu.Unlock()
	// No new frames can enter the QUIC queue until the next warm-up.
	for {
		f, ok := q.audio.take(time.Now())
		if !ok {
			return
		}
		q.peer.audio.redirect(f)
	}
}

func (h *Hub) hasCrossNodeCall() bool { return h.crossNodeCallID() != "" }

func (h *Hub) crossNodeCallID() string {
	h.mu.RLock()
	defer h.mu.RUnlock()
	for _, c := range h.calls {
		if c.remoteAndroidLeg || c.remoteIOSLeg {
			return c.callID
		}
	}
	return ""
}

// DATAGRAM sends may block on the library's congestion-controlled queue.
// They never run on the WSS writer or the WebRTC capture goroutine. The
// watchdog closes a stalled connection, unblocking all of its queues.
func (q *peerQUIC) session(c *quic.Conn) {
	q.mu.Lock()
	q.health.state = "warming"
	q.health.lastGood = time.Time{}
	q.health.activated = time.Time{}
	q.health.reason = ""
	q.health.rtt = 0
	q.health.good = 0
	q.health.packetLoss = 0
	q.probes = [8]peerProbe{}
	q.lastAck = q.health.probeSent
	q.mu.Unlock()
	q.hub.log.Info("Peer QUIC media connected")
	var prev quic.ConnectionStats
	defer func() {
		stats := c.ConnectionStats()
		q.mu.Lock()
		q.metrics.observePackets(stats, prev)
		q.mu.Unlock()
	}()
	var wg sync.WaitGroup
	done := make(chan struct{})
	wg.Go(func() { defer close(done); q.send(c) })
	received := make(chan struct{})
	wg.Go(func() { defer close(received); q.receive(c) })
	defer func() {
		q.unavailable("QUIC disconnected")
		c.CloseWithError(0, "media session ended")
		wg.Wait()
	}()
	ticker := time.NewTicker(peerProbeInterval)
	defer ticker.Stop()
	first := time.Now()
	lastCheck := first
	for {
		select {
		case <-q.ctx.Done():
			return
		case <-c.Context().Done():
			return
		case <-done:
			return
		case <-received:
			return
		case now := <-ticker.C:
			idle := !q.hub.hasCrossNodeCall()
			q.mu.Lock()
			m := &q.health
			m.setIdle(idle, now)
			last := m.lastGood
			if last.IsZero() {
				last = first
			}
			if now.Sub(last) >= peerProbeTimeout && m.timedOut(now) {
				m.degrade(now, "probe timeout")
				if now.Sub(last) >= 2*time.Second {
					q.mu.Unlock()
					return
				}
			}
			if now.Sub(lastCheck) >= time.Second {
				stats := c.ConnectionStats()
				q.metrics.observePackets(stats, prev)
				m.packetLoss = stats.PacketsLost
				sent := stats.PacketsSent - prev.PacketsSent
				// A late ACK can reduce the library's loss estimate.
				if stats.PacketsLost >= prev.PacketsLost+3 && (stats.PacketsLost-prev.PacketsLost)*10 >= sent {
					m.degrade(now, "QUIC loss")
				}
				prev = stats
				lastCheck = now
			}
			q.mu.Unlock()
		}
	}
}

// The same sequence prefix survives a local send failure and WSS fallback.
// Only the accepting transport counts the frame. A successful QUIC enqueue
// is never retried over WSS: stale voice is worse than an isolated loss.
func (q *peerQUIC) enqueue(f peerAudioFrame) bool {
	if len(f.data) > peerDatagramMax {
		return false
	}
	q.mu.Lock()
	defer q.mu.Unlock()
	if !q.health.ready(time.Now()) || q.ctx.Err() != nil {
		return false
	}
	q.audio.enqueue(f)
	return true
}

func (q *peerQUIC) send(c *quic.Conn) {
	tick := time.NewTicker(peerProbeInterval)
	defer tick.Stop()
	var lastProbe time.Time
	for {
		select {
		case <-q.ctx.Done():
			return
		case <-c.Context().Done():
			return
		case now := <-tick.C:
			q.mu.Lock()
			m := &q.health
			size := peerProbeSize
			if m.idle && m.state == "ready" {
				if now.Sub(lastProbe) < peerIdleInterval-peerProbeInterval/2 {
					q.mu.Unlock()
					continue
				}
				size = peerIdleProbeSize
			}
			lastProbe = now
			m.probeSent++
			id := m.probeSent
			q.probes[id%uint64(len(q.probes))] = peerProbe{id, time.Now()}
			q.mu.Unlock()
			p := make([]byte, size)
			p[0] = peerProbePing
			binary.BigEndian.PutUint64(p[1:], id)
			if c.SendDatagram(p) != nil {
				return
			}
		case <-q.audio.ready:
			for {
				f, ok := q.audio.take(time.Now())
				if !ok {
					break
				}
				if c.Context().Err() != nil || q.ctx.Err() != nil || !q.status().ready(time.Now()) {
					q.peer.audio.redirect(f)
					continue
				}
				if err := c.SendDatagram(f.data); err != nil {
					q.peer.audio.redirect(f)
					return
				}
				d := f.direction
				d.mu.Lock()
				d.stats.Sent++
				d.stats.QUICSent++
				d.mu.Unlock()
			}
		}
	}
}

type peerProbe struct {
	id uint64
	at time.Time
}

func (q *peerQUIC) receive(c *quic.Conn) {
	for {
		data, err := c.ReceiveDatagram(q.ctx)
		if err != nil || c.Context().Err() != nil || q.ctx.Err() != nil {
			return
		}
		if len(data) == 0 || len(data) > peerDatagramMax {
			continue
		}
		switch data[0] {
		case peerProbePing:
			if len(data) != peerProbeSize && len(data) != peerIdleProbeSize {
				continue
			}
			data[0] = peerProbePong
			if c.SendDatagram(data) != nil {
				return
			}
		case peerProbePong:
			if len(data) != peerProbeSize && len(data) != peerIdleProbeSize {
				continue
			}
			id := binary.BigEndian.Uint64(data[1:])
			q.mu.Lock()
			p := &q.probes[id%uint64(len(q.probes))]
			if id != 0 && p.id == id && id > q.lastAck {
				now := time.Now()
				if id > q.lastAck+1 {
					q.health.good = 0
				}
				q.lastAck = id
				q.health.pong(now, now.Sub(p.at))
				q.metrics.observeRTT(q.health.rtt)
			}
			q.mu.Unlock()
		case peerAudioV1:
			q.hub.handlePeerAudio(q.peer, data, true)
		}
	}
}
