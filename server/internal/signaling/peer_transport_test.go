package signaling

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

func peerTestSocketPair(t *testing.T) (*clusterPeerConn, *websocket.Conn) {
	t.Helper()
	accepted := make(chan *websocket.Conn, 1)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var up websocket.Upgrader
		ws, err := up.Upgrade(w, r, nil)
		if err == nil {
			accepted <- ws
		}
	}))
	t.Cleanup(srv.Close)
	client, _, err := websocket.DefaultDialer.Dial("ws"+strings.TrimPrefix(srv.URL, "http"), nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = client.Close() })
	p := &clusterPeerConn{
		ws:       <-accepted,
		ctrlCh:   make(chan []byte, 4),
		audio:    peerAudioQueue{ready: make(chan struct{}, 1)},
		closedCh: make(chan struct{}),
	}
	t.Cleanup(p.close)
	return p, client
}

func TestPeerControlChunksLegacyFallbackAndBounds(t *testing.T) {
	payload := bytes.Repeat([]byte("x"), 2*peerChunkBytes+11)
	legacy := peerControlWrite{pending: payload}
	if kind, raw := legacy.next(false); kind != websocket.TextMessage || !bytes.Equal(payload, raw) {
		t.Fatal("unnegotiated control must be a single legacy text message")
	}
	short := peerControlWrite{pending: payload[:32]}
	if kind, _ := short.next(true); kind != websocket.TextMessage {
		t.Fatal("small messages must not be chunked")
	}
	first := []byte{peerChunkMagic, peerChunkFirst, 'a'}
	last := []byte{peerChunkMagic, peerChunkLast, 'b'}
	now := time.Now()
	var r peerControlRead
	if _, ok := r.appendChunk(last, now); ok {
		t.Fatal("accepted a continuation without a first chunk")
	}
	if _, ok := r.appendChunk(first, now); !ok {
		t.Fatal("rejected first chunk")
	}
	if _, ok := r.appendChunk(first, now); ok {
		t.Fatal("accepted two interleaved controls")
	}
	if _, ok := r.appendChunk(last, now.Add(peerChunkTimeout)); ok {
		t.Fatal("expired partial message accepted")
	}
	r.pending = make([]byte, peerMaxControlBytes)
	if _, ok := r.appendChunk(last, now); ok {
		t.Fatal("reassembly exceeded the message limit")
	}
}

func TestPeerControlBudgetLeavesRoomForSmallMessages(t *testing.T) {
	p := &clusterPeerConn{ctrlCh: make(chan []byte, 3)}
	large := make([]byte, peerMaxControlBytes)
	if !p.queueControl(large) || !p.queueControl(large) || p.queueControl(large) {
		t.Fatal("unexpected large message admission")
	}
	if !p.queueControl([]byte("hangup")) || p.largeControlBytes.Load() != peerControlBudget {
		t.Fatal("large controls exhausted the small control reserve")
	}
}

func TestPeerSessionNegotiatesChunksAndMeasuresRTT(t *testing.T) {
	for _, node := range []string{"legacy", "modern"} {
		t.Run(node, func(t *testing.T) {
			h := NewHub(HubConfig{})
			defer h.Close()
			p, client := peerTestSocketPair(t)
			done := make(chan struct{})
			go func() {
				defer close(done)
				h.runClusterPeerSession(t.Context(), p.ws)
			}()
			defer func() {
				_ = client.Close()
				<-done
			}()
			_ = client.SetReadDeadline(time.Now().Add(4 * time.Second))
			var hello peerWireFrame
			if err := client.ReadJSON(&hello); err != nil || hello.Kind != "hello" || !hello.ControlChunks {
				t.Fatalf("missing hello with capability: %v", err)
			}
			modern := node == "modern"
			if err := client.WriteJSON(peerWireFrame{Kind: "hello", NodeID: node, ControlChunks: modern}); err != nil {
				t.Fatal(err)
			}
			waitFor(t, "peer hello", func() bool { return h.RuntimeStatus()["peer_node_id"] == node })
			h.mu.RLock()
			peer := h.clusterPeer
			h.mu.RUnlock()
			waitFor(t, "echoed ping", func() bool { return peer.ping.rtt(time.Now()) > 0 })
			payload := bytes.Repeat([]byte("x"), 2*peerChunkBytes)
			if !h.sendPeerControl(peer, &peerWireFrame{Kind: "envelope", EnvelopeProto: payload}) {
				t.Fatal("control admission failed")
			}
			var partial peerControlRead
			for {
				kind, raw, err := client.ReadMessage()
				if err != nil {
					t.Fatal(err)
				}
				if (kind == websocket.BinaryMessage) != modern {
					t.Fatal("wire format did not match negotiated capability")
				}
				if modern {
					var ok bool
					raw, ok = partial.appendChunk(raw, time.Now())
					if !ok {
						t.Fatal("could not reassemble control")
					}
					if raw == nil {
						continue
					}
				}
				var got peerWireFrame
				if err := json.Unmarshal(raw, &got); err != nil || !bytes.Equal(payload, got.EnvelopeProto) {
					t.Fatal("corrupt large control")
				}
				break
			}
			if peer.largeControlBytes.Load() != 0 {
				t.Fatal("large control byte budget leaked")
			}
		})
	}
}

func TestPeerControlReaderKeepsAudioLiveAndControlsOrdered(t *testing.T) {
	h, _, _ := newDialTestHub(t, true)
	p, client := peerTestSocketPair(t)
	h.clusterPeer = p
	h.calls["c"] = &activeCall{callID: "c"}
	if _, err := h.cfg.Media.GetOrCreateSession("c"); err != nil {
		t.Fatal(err)
	}
	gate := make(chan struct{})
	release := sync.OnceFunc(func() { close(gate) })
	seen := make(chan []byte, 3)
	done := make(chan struct{})
	go func() {
		defer close(done)
		h.readClusterPeerPump(t.Context(), p, func(raw []byte) {
			seen <- raw
			<-gate // simulate a blocked database transaction
		})
	}()
	defer func() {
		release()
		p.close()
		<-done
	}()
	write := func(kind int, raw []byte) {
		t.Helper()
		if err := client.WriteMessage(kind, raw); err != nil {
			t.Fatal(err)
		}
	}
	write(websocket.TextMessage, []byte("first"))
	waitFor(t, "first control", func() bool { return len(seen) == 1 })
	payload := bytes.Repeat([]byte("a"), peerChunkBytes+7)
	w := peerControlWrite{pending: payload}
	write(w.next(true))
	// A valid RTP header for the Android-to-iOS leg followed by a malformed
	// iOS-to-Android packet. Both must be handled while the control is blocked.
	write(websocket.BinaryMessage, []byte{'R', 1, 1, 'c', 0x80, 111, 0, 1, 0, 0, 3, 192, 0, 0, 0, 1, 0xf8, 0xff, 0xfe})
	write(websocket.BinaryMessage, []byte{'R', 2, 1, 'c', 0})
	write(w.next(true))
	write(websocket.TextMessage, []byte("last"))
	waitFor(t, "audio during blocked control", func() bool {
		s := h.peerAudioSnapshot("c")
		return s.AndroidToIOS.Received == 1 && s.AndroidToIOS.InjectErrors == 0 &&
			s.IOSToAndroid.Received == 1 && s.IOSToAndroid.InjectErrors == 1
	})
	if len(seen) != 1 {
		t.Fatal("concurrent controls overtook a blocked message")
	}
	release()
	waitFor(t, "ordered controls", func() bool { return len(seen) == 3 })
	if string(<-seen) != "first" || !bytes.Equal(<-seen, payload) || string(<-seen) != "last" {
		t.Fatal("control ordering or content changed")
	}
}

func TestPeerWriterYieldsToBothAudioAndControl(t *testing.T) {
	h, _, _ := newDialTestHub(t, false)
	p, client := peerTestSocketPair(t)
	p.controlChunks.Store(true)
	payload := bytes.Repeat([]byte("b"), peerChunkBytes+5)
	if !p.queueControl(payload) || !p.queueControl([]byte("next")) {
		t.Fatal("control admission failed")
	}
	var d peerAudioDirection
	done := make(chan struct{})
	go func() {
		defer close(done)
		for i := range peerAudioCapacity {
			p.audio.enqueue(peerAudioFrame{[]byte{'R', byte(i)}, time.Now(), &d})
		}
		h.writeClusterPeerPump(p)
	}()
	defer func() {
		p.close()
		<-done
	}()
	_ = client.SetReadDeadline(time.Now().Add(4 * time.Second))
	var r peerControlRead
	var audio int
	var complete bool
	for {
		kind, data, err := client.ReadMessage()
		if err != nil {
			t.Fatal(err)
		}
		if kind == websocket.TextMessage {
			if string(data) != "next" || !complete || audio != peerAudioCapacity {
				t.Fatal("unexpected message order")
			}
			break
		}
		if data[0] == peerRTPMagicByte {
			if int(data[1]) != audio {
				t.Fatal("audio packets reordered")
			}
			audio++
			continue
		}
		if r.pending == nil && audio != peerAudioBurst {
			t.Fatal("control did not progress during an audio burst")
		}
		raw, ok := r.appendChunk(data, time.Now())
		if !ok {
			t.Fatal("invalid chunk")
		}
		if raw != nil {
			if !bytes.Equal(raw, payload) || audio <= peerAudioBurst {
				t.Fatal("audio did not progress during a large control")
			}
			complete = true
		}
	}
	if d.snapshot().Sent != peerAudioCapacity {
		t.Fatal("missing successful write counters")
	}
	p.close()
	<-done
	if err := p.writeAudio(peerAudioFrame{[]byte{'R'}, time.Now(), &d}); err == nil || d.snapshot().WriteErrors != 1 {
		t.Fatal("failed audio write was not counted")
	}
}
