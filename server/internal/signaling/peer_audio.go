package signaling

import (
	"encoding/binary"
	"slices"
	"sync"
	"sync/atomic"
	"time"

	"github.com/cellbridge/server/internal/media"
)

const (
	peerAudioCapacity = 6 // 20 ms Opus packets
	peerAudioMaxAge   = 120 * time.Millisecond
	peerPingInterval  = 3 * time.Second
)

// Sent counts accepted WSS writes and QUIC DATAGRAM sends, not remote playout.
type peerAudioDirectionSnapshot struct {
	Queued              uint64            `json:"queued"`
	Sent                uint64            `json:"sent"`
	QUICSent            uint64            `json:"quic_sent"`
	QUICReceived        uint64            `json:"quic_received"`
	Sequenced           uint64            `json:"sequenced"`
	Sequence            peerSequenceStats `json:"sequence"`
	Dropped             uint64            `json:"dropped"`
	DroppedFull         uint64            `json:"dropped_full"`
	DroppedExpired      uint64            `json:"dropped_expired"`
	DroppedDisconnected uint64            `json:"dropped_disconnected"`
	PeakEnqueued10Ms    uint32            `json:"peak_enqueued_10ms"`
	WriteErrors         uint64            `json:"write_errors"`
	Received            uint64            `json:"received"`
	InjectErrors        uint64            `json:"inject_errors"`
	MaxQueueMs          uint32            `json:"max_queue_ms"`
	WindowQueueMs       uint32            `json:"window_queue_ms"`
}

type peerAudioSnapshot struct {
	RTTMs        uint32
	QUIC         bool
	AndroidToIOS peerAudioDirectionSnapshot
	IOSToAndroid peerAudioDirectionSnapshot
}

type peerAudioCounters struct {
	androidToIOS peerAudioDirection
	iosToAndroid peerAudioDirection
}

type peerAudioDirection struct {
	ended        atomic.Bool
	outSeq       atomic.Uint64
	inSeq        peerSequence
	mu           sync.Mutex
	stats        peerAudioDirectionSnapshot
	burstStart   time.Time
	burstPackets uint32
}

// Count arrivals in non-overlapping 10 ms windows anchored at the first
// packet. A normal 20 ms Opus stream peaks at one, even across DTX gaps.
func (d *peerAudioDirection) recordEnqueue(now time.Time, closed bool) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.stats.Queued++
	if closed {
		d.stats.Dropped++
		d.stats.DroppedDisconnected++
		return
	}
	if age := now.Sub(d.burstStart); age < 0 || age >= 10*time.Millisecond {
		d.burstStart, d.burstPackets = now, 0
	}
	d.burstPackets++
	d.stats.PeakEnqueued10Ms = max(d.stats.PeakEnqueued10Ms, d.burstPackets)
}

func (d *peerAudioDirection) snapshot() peerAudioDirectionSnapshot {
	d.mu.Lock()
	defer d.mu.Unlock()
	out := d.stats
	out.Sequence = d.inSeq.snapshot()
	d.stats.WindowQueueMs = 0
	return out
}

func (h *Hub) peerAudioSnapshot(callID string) peerAudioSnapshot {
	h.mu.RLock()
	defer h.mu.RUnlock()
	return h.peerAudioSnapshotLocked(h.calls[callID])
}

func (h *Hub) peerAudioSnapshotLocked(c *activeCall) peerAudioSnapshot {
	if c == nil {
		return peerAudioSnapshot{}
	}
	out := peerAudioSnapshot{
		AndroidToIOS: c.peerAudio.androidToIOS.snapshot(),
		IOSToAndroid: c.peerAudio.iosToAndroid.snapshot(),
	}
	if peer := h.clusterPeer; peer != nil {
		now := time.Now()
		if m := peer.quic.status(); m.ready(now) {
			out.QUIC = true
			out.RTTMs = uint32(max(1, m.rtt.Round(time.Millisecond).Milliseconds()))
		} else {
			out.RTTMs = peer.ping.rtt(now)
		}
	}
	return out
}

func (h *Hub) finishPeerAudioLocked(c *activeCall) peerAudioSnapshot {
	c.peerAudio.androidToIOS.ended.Store(true)
	c.peerAudio.iosToAndroid.ended.Store(true)
	if peer := h.clusterPeer; peer != nil {
		peer.audio.purgeEnded()
		if peer.quic != nil {
			peer.quic.audio.purgeEnded()
		}
	}
	return h.peerAudioSnapshotLocked(c)
}

type peerAudioFrame struct {
	data      []byte
	enqueued  time.Time
	direction *peerAudioDirection
}

// Capacity protects against bursts. The separate monotonic deadline also
// removes stale packets after a write stalls during a period of silence.
type peerAudioQueue struct {
	mu     sync.Mutex
	frames []peerAudioFrame
	ready  chan struct{}
	closed bool
}

func (q *peerAudioQueue) enqueue(f peerAudioFrame) {
	q.put(f, false)
}

// Transfer ownership of a frame already counted by the first queue.
func (q *peerAudioQueue) redirect(f peerAudioFrame) {
	q.put(f, true)
}

func (q *peerAudioQueue) put(f peerAudioFrame, redirected bool) {
	q.mu.Lock()
	defer q.mu.Unlock()
	if f.direction.ended.Load() {
		return
	}
	if !redirected {
		f.direction.recordEnqueue(f.enqueued, q.closed)
	} else if q.closed {
		d := f.direction
		d.mu.Lock()
		d.stats.Dropped++
		d.stats.DroppedDisconnected++
		d.mu.Unlock()
	}
	if q.closed {
		return
	}
	now := f.enqueued
	if redirected {
		now = time.Now()
	}
	// A slow QUIC send can fail after newer frames have gone to WSS.
	// Keep the six freshest frames, preserving the original deadlines.
	pos := len(q.frames)
	for pos > 0 && q.frames[pos-1].enqueued.After(f.enqueued) {
		pos--
	}
	q.frames = slices.Insert(q.frames, pos, f)
	for len(q.frames) > 0 && (len(q.frames) > peerAudioCapacity || now.Sub(q.frames[0].enqueued) >= peerAudioMaxAge) {
		q.removeFirst(now, true)
	}
	if len(q.frames) == 0 {
		return
	}
	select {
	case q.ready <- struct{}{}:
	default:
	}
}

// removeFirst runs under q.mu. Never hold this lock over network I/O.
func (q *peerAudioQueue) removeFirst(now time.Time, drop bool) peerAudioFrame {
	f := q.frames[0]
	q.frames = slices.Delete(q.frames, 0, 1)
	age := uint32(max(0, now.Sub(f.enqueued).Milliseconds()))
	d := f.direction
	d.mu.Lock()
	d.stats.WindowQueueMs = max(d.stats.WindowQueueMs, age)
	d.stats.MaxQueueMs = max(d.stats.MaxQueueMs, age)
	if drop {
		d.stats.Dropped++
		switch {
		case q.closed:
			d.stats.DroppedDisconnected++
		case now.Sub(f.enqueued) >= peerAudioMaxAge:
			d.stats.DroppedExpired++
		default:
			d.stats.DroppedFull++
		}
	}
	d.mu.Unlock()
	return f
}

func (q *peerAudioQueue) take(now time.Time) (peerAudioFrame, bool) {
	q.mu.Lock()
	defer q.mu.Unlock()
	for len(q.frames) > 0 {
		expired := now.Sub(q.frames[0].enqueued) >= peerAudioMaxAge
		f := q.removeFirst(now, expired)
		if !expired && !f.direction.ended.Load() {
			return f, true
		}
	}
	return peerAudioFrame{}, false
}

func (q *peerAudioQueue) purgeEnded() {
	q.mu.Lock()
	defer q.mu.Unlock()
	q.frames = slices.DeleteFunc(q.frames, func(f peerAudioFrame) bool { return f.direction.ended.Load() })
}

func (q *peerAudioQueue) close() {
	q.mu.Lock()
	defer q.mu.Unlock()
	q.closed = true
	now := time.Now()
	for len(q.frames) > 0 {
		q.removeFirst(now, true)
	}
}

// Legacy WSS uses R | direction | id length | call id | RTP. Once both
// peers support v1, prefix both paths with V | uint64 directional sequence.
// Sequences follow a call across transport switches and WSS reconnects.
func (h *Hub) ForwardLocalTrackRTP(callID string, fromLeg media.Leg, rawRTP []byte) {
	if len(callID) == 0 || len(callID) > 250 || len(rawRTP) == 0 {
		return
	}
	now := time.Now()
	h.mu.RLock()
	c, peer := h.calls[callID], h.clusterPeer
	h.mu.RUnlock()
	if c == nil {
		return
	}
	d, direction := &c.peerAudio.androidToIOS, peerRTPDirAndroidToIOS
	if fromLeg == media.LegIOS {
		d, direction = &c.peerAudio.iosToAndroid, peerRTPDirIOSToAndroid
	}
	if peer == nil {
		d.mu.Lock()
		d.stats.Dropped++
		d.stats.DroppedDisconnected++
		d.mu.Unlock()
		return
	}
	hybrid := peer.quic != nil && peer.quic.negotiated.Load()
	header := 0
	if hybrid {
		header = 9
	}
	data := make([]byte, header+3+len(callID)+len(rawRTP))
	if hybrid {
		data[0] = peerAudioV1
		binary.BigEndian.PutUint64(data[1:], d.outSeq.Add(1))
	}
	buf := data[header:]
	buf[0], buf[1], buf[2] = peerRTPMagicByte, direction, byte(len(callID))
	copy(buf[3:], callID)
	copy(buf[3+len(callID):], rawRTP)
	frame := peerAudioFrame{data: data, enqueued: now, direction: d}
	if !hybrid || !peer.quic.enqueue(frame) {
		peer.audio.enqueue(frame)
	}
}

func (h *Hub) handlePeerAudio(peer *clusterPeerConn, data []byte, viaQUIC bool) {
	select {
	case <-peer.closedCh:
		return
	default:
	}
	var seq uint64
	if len(data) >= 9 && data[0] == peerAudioV1 {
		if peer.quic == nil || peer.quic.local == nil {
			return
		}
		seq = binary.BigEndian.Uint64(data[1:9])
		if seq == 0 {
			return
		}
		data = data[9:]
	} else if viaQUIC {
		return
	}
	if len(data) < 5 || data[0] != peerRTPMagicByte || h.cfg.Media == nil {
		return
	}
	offset := 3 + int(data[2])
	if offset <= 3 || len(data) <= offset {
		return
	}
	callID := string(data[3:offset])
	h.mu.RLock()
	c := h.calls[callID]
	current := h.clusterPeer == peer && c != nil
	if current && seq != 0 {
		current = (data[1] == peerRTPDirIOSToAndroid && c.remoteIOSLeg) ||
			(data[1] == peerRTPDirAndroidToIOS && c.remoteAndroidLeg)
	}
	h.mu.RUnlock()
	if !current {
		return
	}
	d, leg := &c.peerAudio.androidToIOS, media.LegIOS
	if data[1] == peerRTPDirIOSToAndroid {
		d, leg = &c.peerAudio.iosToAndroid, media.LegAndroid
	} else if data[1] != peerRTPDirAndroidToIOS {
		return
	}
	if d.ended.Load() || (seq != 0 && !d.inSeq.accept(seq, time.Now())) {
		return
	}
	sess, ok := h.cfg.Media.GetSession(callID)
	failed := !ok || sess.InjectRemotePeerRTP(leg, data[offset:]) != nil
	d.mu.Lock()
	d.stats.Received++
	if seq != 0 {
		d.stats.Sequenced++
	}
	if viaQUIC {
		d.stats.QUICReceived++
	}
	if failed {
		d.stats.InjectErrors++
	}
	d.mu.Unlock()
}

// An opaque sequence in a standard WebSocket ping also works with older
// peers. Elapsed time is local and monotonic, independent of clock skew.
type peerPing struct {
	mu       sync.Mutex
	sequence uint64
	sentAt   time.Time
	sampleAt time.Time
	rttMs    uint32
}

func (p *peerPing) start(now time.Time) []byte {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.sentAt = now
	p.sequence++
	return binary.BigEndian.AppendUint64(nil, p.sequence)
}

func (p *peerPing) pong(payload string, now time.Time) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if len(payload) != 8 || binary.BigEndian.Uint64([]byte(payload)) != p.sequence || p.sentAt.IsZero() {
		return
	}
	p.rttMs = uint32(max(1, now.Sub(p.sentAt).Round(time.Millisecond).Milliseconds()))
	p.sampleAt = now
	p.sentAt = time.Time{}
}

func (p *peerPing) rtt(now time.Time) uint32 {
	p.mu.Lock()
	defer p.mu.Unlock()
	if now.Sub(p.sampleAt) > 3*peerPingInterval {
		return 0
	}
	return p.rttMs
}
