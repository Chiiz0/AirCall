package signaling

import (
	"sync"
	"testing"
	"time"

	"github.com/cellbridge/server/internal/media"
)

func TestPeerAudioDropsOldestAndExpiresWithoutNewTraffic(t *testing.T) {
	var q peerAudioQueue
	var d peerAudioDirection
	start := time.Now()
	for n := range peerAudioCapacity + 2 {
		q.enqueue(peerAudioFrame{[]byte{byte(n)}, start.Add(time.Duration(n) * time.Millisecond), &d})
	}
	for i := 2; i < peerAudioCapacity+2; i++ {
		f, ok := q.take(start.Add(30 * time.Millisecond))
		if !ok || int(f.data[0]) != i {
			t.Fatalf("expected retained packet %d in order", i)
		}
	}
	if s := d.snapshot(); s.Queued != peerAudioCapacity+2 || s.Dropped != 2 || s.MaxQueueMs != 28 || s.WindowQueueMs != 28 {
		t.Fatalf("unexpected queue totals: %+v", s)
	}
	if s := d.snapshot(); s.WindowQueueMs != 0 || s.MaxQueueMs != 28 || s.Dropped != 2 {
		t.Fatalf("window read changed cumulative counters: %+v", s)
	}
	q.enqueue(peerAudioFrame{[]byte{9}, start, &d})
	if _, ok := q.take(start.Add(peerAudioMaxAge)); ok {
		t.Fatal("a frame at the playout deadline must not be replayed")
	}
	if s := d.snapshot(); s.Dropped != 3 || s.DroppedFull != 2 || s.DroppedExpired != 1 ||
		s.DroppedDisconnected != 0 || s.MaxQueueMs != uint32(peerAudioMaxAge.Milliseconds()) {
		t.Fatalf("missing expiration counters: %+v", s)
	}
}

func TestPeerAudioBurstAfterGap(t *testing.T) {
	var q peerAudioQueue
	var d peerAudioDirection
	start := time.Now()
	for i := range 3 {
		now := start.Add(time.Duration(i) * 20 * time.Millisecond)
		q.enqueue(peerAudioFrame{nil, now, &d})
		q.take(now)
	}
	if s := d.snapshot(); s.PeakEnqueued10Ms != 1 {
		t.Fatalf("ordinary 20 ms stream counted as burst: %+v", s)
	}
	start = start.Add(4 * time.Second)
	for i := range 194 {
		q.enqueue(peerAudioFrame{nil, start.Add(time.Duration(i) * time.Microsecond), &d})
	}
	if s := d.snapshot(); s.PeakEnqueued10Ms != 194 || s.DroppedFull != 188 ||
		s.Dropped != 188 || s.MaxQueueMs != 0 || len(q.frames) != peerAudioCapacity {
		t.Fatalf("missing sub-millisecond capacity drops: %+v", s)
	}
	q.enqueue(peerAudioFrame{nil, start.Add(10 * time.Millisecond), &d})
	if s := d.snapshot(); s.PeakEnqueued10Ms != 194 {
		t.Fatalf("10 ms boundary changed previous peak: %+v", s)
	}
}

func TestPeerAudioPerCallCleanupAndReconnect(t *testing.T) {
	h, _, _ := newDialTestHub(t, false)
	a, b := &activeCall{callID: "a"}, &activeCall{callID: "b"}
	h.calls["a"], h.calls["b"] = a, b
	h.clusterPeer = &clusterPeerConn{}
	h.ForwardLocalTrackRTP("a", media.LegIOS, []byte{1})
	h.ForwardLocalTrackRTP("b", media.LegAndroid, []byte{2})
	h.mu.Lock()
	s := h.finishPeerAudioLocked(a)
	delete(h.calls, "a")
	h.mu.Unlock()
	if s.IOSToAndroid.Queued != 1 || s.AndroidToIOS.Queued != 0 {
		t.Fatalf("unexpected final totals: %+v", s)
	}
	if frames := h.clusterPeer.audio.frames; len(frames) != 1 || frames[0].direction != &b.peerAudio.androidToIOS {
		t.Fatal("hangup must purge only its own audio")
	}
	h.clusterPeer.audio.close()
	h.ForwardLocalTrackRTP("b", media.LegAndroid, []byte{3})
	h.clusterPeer = nil
	h.ForwardLocalTrackRTP("b", media.LegAndroid, []byte{4})
	h.clusterPeer = &clusterPeerConn{}
	h.ForwardLocalTrackRTP("b", media.LegAndroid, []byte{5})
	if s := h.peerAudioSnapshot("b").AndroidToIOS; s.Queued != 3 || s.Dropped != 3 ||
		s.DroppedDisconnected != 3 || s.DroppedFull != 0 || s.DroppedExpired != 0 {
		t.Fatalf("call counters were not preserved across reconnect: %+v", s)
	}
	if s := h.peerAudioSnapshot("a"); s != (peerAudioSnapshot{}) {
		t.Fatal("ended call still has telemetry")
	}
}

func TestPeerAudioConcurrentEndAndSampling(t *testing.T) {
	h, _, _ := newDialTestHub(t, false)
	c := &activeCall{callID: "race"}
	h.calls[c.callID] = c
	h.clusterPeer = &clusterPeerConn{}
	var wg sync.WaitGroup
	wg.Go(func() {
		for range 100 {
			h.ForwardLocalTrackRTP(c.callID, media.LegAndroid, []byte{1})
		}
	})
	wg.Go(func() {
		for range 100 {
			h.peerAudioSnapshot(c.callID)
		}
	})
	wg.Go(func() {
		h.mu.Lock()
		h.finishPeerAudioLocked(c)
		delete(h.calls, c.callID)
		h.mu.Unlock()
	})
	wg.Wait()
	if _, ok := h.clusterPeer.audio.take(time.Now()); ok {
		t.Fatal("queued audio survived hangup")
	}
}

func TestPeerPingRequiresMatchingPongAndRecentSample(t *testing.T) {
	var p peerPing
	start := time.Now()
	stale := string(p.start(start.Add(-peerPingInterval)))
	current := string(p.start(start))
	p.pong(stale, start)
	p.pong("", start)
	if p.rtt(start) != 0 {
		t.Fatal("unexpected RTT from a stale or unsolicited pong")
	}
	p.pong(current, start.Add(47*time.Millisecond))
	p.pong(current, start.Add(time.Second))
	if got := p.rtt(start.Add(time.Second)); got != 47 {
		t.Fatalf("RTT=%d, want 47ms", got)
	}
	if p.rtt(start.Add(4*peerPingInterval)) != 0 {
		t.Fatal("expired RTT still reported")
	}
}
