package signaling

import (
	"context"
	"sync/atomic"
	"time"

	"github.com/gorilla/websocket"
)

const (
	peerMaxControlBytes = 16 << 20 // Existing WebSocket message limit.
	peerControlBudget   = 2 * peerMaxControlBytes
	peerChunkBytes      = 8 << 10
	peerChunkTimeout    = 10 * time.Second
	peerChunkMagic      = byte('C') // distinct from RTP 'R'
	peerChunkFirst      = byte(1)
	peerChunkLast       = byte(2)
	peerAudioBurst      = 3
)

// The sender may be called while holding the hub lock, so admission must
// never block. Budget large snapshots separately from small call controls.
func (p *clusterPeerConn) queueControl(raw []byte) bool {
	select {
	case <-p.closedCh:
		return false
	default:
	}
	if len(raw) > peerMaxControlBytes {
		return false
	}
	n := int64(0)
	if len(raw) > peerChunkBytes {
		n = int64(len(raw))
		if p.largeControlBytes.Add(n) > peerControlBudget {
			p.largeControlBytes.Add(-n)
			return false
		}
	}
	select {
	case <-p.closedCh:
	case p.ctrlCh <- raw:
		return true
	default:
	}
	p.largeControlBytes.Add(-n)
	return false
}

// A WebSocket cannot interleave two fragmented data messages. Negotiated
// chunks are separate binary messages, ordered on the same TLS connection.
// Only RTP (and WS ping/pong) may intervene before the final chunk.
type peerControlWrite struct {
	pending []byte
	started bool
}

func (w *peerControlWrite) next(allowChunks bool) (int, []byte) {
	if !w.started && (!allowChunks || len(w.pending) <= peerChunkBytes) {
		raw := w.pending
		w.pending = nil
		return websocket.TextMessage, raw
	}
	n := min(len(w.pending), peerChunkBytes)
	part := make([]byte, 2+n)
	part[0] = peerChunkMagic
	if !w.started {
		part[1] |= peerChunkFirst
		w.started = true
	}
	copy(part[2:], w.pending[:n])
	w.pending = w.pending[n:]
	if len(w.pending) == 0 {
		part[1] |= peerChunkLast
		w.pending = nil
		w.started = false
	}
	return websocket.BinaryMessage, part
}

type peerControlRead struct {
	pending []byte
	expires time.Time
}

func (r *peerControlRead) appendChunk(data []byte, now time.Time) (complete []byte, valid bool) {
	if len(data) <= 2 || len(data) > peerChunkBytes+2 || data[0] != peerChunkMagic {
		return nil, false
	}
	flags := data[1]
	first := flags&peerChunkFirst != 0
	if flags & ^(peerChunkFirst|peerChunkLast) != 0 || first != (r.pending == nil) {
		return nil, false
	}
	if first {
		r.expires = now.Add(peerChunkTimeout)
	}
	if !now.Before(r.expires) || len(r.pending)+len(data)-2 > peerMaxControlBytes {
		return nil, false
	}
	r.pending = append(r.pending, data[2:]...)
	if flags&peerChunkLast == 0 {
		return nil, true
	}
	complete = r.pending
	*r = peerControlRead{}
	return complete, true
}

// One worker maintains control ordering. Backpressure is bounded by count
// and bytes, including the command being processed, without dropping hangups.
func (h *Hub) readClusterPeerPump(ctx context.Context, peer *clusterPeerConn, handle func([]byte)) {
	controls := make(chan []byte, peerControlChanBuffer)
	released := make(chan struct{}, 1)
	done := make(chan struct{})
	var queuedBytes atomic.Int64
	go func() {
		defer close(done)
		for raw := range controls {
			h.mu.RLock()
			current := h.clusterPeer == peer
			h.mu.RUnlock()
			if !current || ctx.Err() != nil {
				return
			}
			handle(raw)
			queuedBytes.Add(-int64(len(raw)))
			select {
			case released <- struct{}{}:
			default:
			}
		}
	}()
	defer func() {
		close(controls)
		<-done
	}()

	var partial peerControlRead
	ws := peer.ws
	ws.SetReadLimit(peerMaxControlBytes)
	refresh := func(now time.Time) error {
		deadline := now.Add(wsPongWait)
		if partial.pending != nil && partial.expires.Before(deadline) {
			deadline = partial.expires
		}
		return ws.SetReadDeadline(deadline)
	}
	ws.SetPongHandler(func(payload string) error {
		now := time.Now()
		peer.ping.pong(payload, now)
		return refresh(now)
	})
	for {
		_ = refresh(time.Now())
		kind, data, err := ws.ReadMessage()
		if err != nil {
			return
		}
		if kind == websocket.BinaryMessage {
			if len(data) == 0 || data[0] != peerChunkMagic {
				h.handlePeerAudio(peer, data, false)
				continue
			}
			var ok bool
			data, ok = partial.appendChunk(data, time.Now())
			if !ok {
				return
			}
			if data == nil {
				continue
			}
		} else if partial.pending != nil {
			return // A control message overtook an unfinished one.
		}

		// Only this reader reserves bytes. A slow consumer cannot cause
		// unbounded allocations even if every message is a large snapshot.
		for queuedBytes.Load()+int64(len(data)) > peerControlBudget {
			select {
			case <-released:
			case <-peer.closedCh:
				return
			case <-done:
				return
			case <-ctx.Done():
				return
			}
		}
		queuedBytes.Add(int64(len(data)))
		select {
		case controls <- data:
		case <-peer.closedCh:
			return
		case <-done:
			return
		case <-ctx.Done():
			return
		}
	}
}

// The sole writer checks for fresh audio between control chunks. After a
// bounded burst a pending control message also makes forward progress.
func (h *Hub) writeClusterPeerPump(peer *clusterPeerConn) {
	defer peer.close()
	tick := time.NewTicker(peerPingInterval)
	defer tick.Stop()
	var ctrl peerControlWrite
	burst := 0
	ping := true
	for {
		select {
		case <-peer.closedCh:
			return
		case <-tick.C:
			ping = true
		default:
		}
		if ping {
			ping = false
			now := time.Now()
			if err := peer.ws.WriteControl(websocket.PingMessage, peer.ping.start(now), now.Add(wsWriteWait)); err != nil {
				return
			}
		}
		if ctrl.pending == nil {
			select {
			case ctrl.pending = <-peer.ctrlCh:
			default:
			}
		}
		if ctrl.pending == nil || burst < peerAudioBurst {
			if f, ok := peer.audio.take(time.Now()); ok {
				if err := peer.writeAudio(f); err != nil {
					return
				}
				burst++
				continue
			}
		}
		if ctrl.pending != nil {
			if !ctrl.started && len(ctrl.pending) > peerChunkBytes {
				peer.largeControlBytes.Add(-int64(len(ctrl.pending)))
			}
			kind, data := ctrl.next(peer.controlChunks.Load())
			_ = peer.ws.SetWriteDeadline(time.Now().Add(wsWriteWait))
			if err := peer.ws.WriteMessage(kind, data); err != nil {
				return
			}
			burst = 0
			continue
		}
		burst = 0
		select {
		case <-peer.closedCh:
			return
		case <-tick.C:
			ping = true
		case ctrl.pending = <-peer.ctrlCh:
		case <-peer.audio.ready:
		}
	}
}

func (p *clusterPeerConn) writeAudio(f peerAudioFrame) error {
	if f.direction.ended.Load() {
		return nil
	}
	_ = p.ws.SetWriteDeadline(time.Now().Add(wsWriteWait))
	err := p.ws.WriteMessage(websocket.BinaryMessage, f.data)
	d := f.direction
	d.mu.Lock()
	if err == nil {
		d.stats.Sent++
	} else {
		d.stats.WriteErrors++
	}
	d.mu.Unlock()
	return err
}
