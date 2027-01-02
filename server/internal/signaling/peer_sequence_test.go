package signaling

import (
	"math"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestPeerSequenceRepairAndDeduplicate(t *testing.T) {
	var s peerSequence
	start := time.Now()
	if s.accept(0, start) || !s.accept(3, start) || s.accept(3, start) {
		t.Fatal("expected only the first copy of sequence 3")
	}
	if got := s.snapshot(); got != (peerSequenceStats{Lost: 2, Duplicates: 1}) {
		t.Fatalf("initial gaps: %+v", got)
	}
	if !s.accept(1, start) || !s.accept(4, start) || !s.accept(2, start) ||
		s.accept(1, start) || s.accept(2, start) || s.accept(0, start) {
		t.Fatal("only missing frames may fill the gaps")
	}
	want := peerSequenceStats{Reordered: 2, Duplicates: 3}
	if got := s.snapshot(); got != want || s.snapshot() != want {
		t.Fatalf("repaired counters: %+v", got)
	}
}

func TestPeerSequenceGapDeadlines(t *testing.T) {
	var s peerSequence
	start := time.Now()
	edge := start.Add(peerAudioMaxAge)
	if !s.accept(3, start) || !s.accept(5, edge.Add(-time.Millisecond)) ||
		!s.accept(1, edge.Add(-time.Nanosecond)) || s.accept(2, edge) ||
		s.accept(2, edge) || !s.accept(4, edge) {
		t.Fatal("each gap must expire relative to its first observation")
	}
	// A pause without a sequence gap is not packet loss.
	if !s.accept(6, edge.Add(time.Minute)) {
		t.Fatal("first fresh frame after silence rejected")
	}
	if got := s.snapshot(); got != (peerSequenceStats{Lost: 1, Reordered: 2, Late: 1, Duplicates: 1}) {
		t.Fatalf("deadline counters: %+v", got)
	}
}

func TestPeerSequenceDistanceAndHistory(t *testing.T) {
	var s peerSequence
	now := time.Now()
	// Simulate a burst arriving after a transport switch, all at once.
	if !s.accept(1, now) || !s.accept(2+peerAudioCapacity, now) ||
		s.accept(2, now) || !s.accept(3, now) || s.accept(1, now) {
		t.Fatal("unexpected reorder horizon or duplicate classification")
	}
	if !s.accept(64, now) || s.accept(1, now) || !s.accept(65, now) || s.accept(1, now) {
		t.Fatal("stale packets must never be played after history eviction")
	}
	if got := s.snapshot(); got != (peerSequenceStats{Lost: 60, Reordered: 1, Late: 2, Duplicates: 2}) {
		t.Fatalf("history counters: %+v", got)
	}
}

func TestPeerSequenceHugeJump(t *testing.T) {
	var s peerSequence
	now := time.Now()
	const high = math.MaxUint64
	if !s.accept(1, now) || !s.accept(high, now) || !s.accept(high-1, now) ||
		s.accept(high, now) || s.accept(1, now) || s.accept(0, now) {
		t.Fatal("large jump corrupted the sequence window")
	}
	if got := s.snapshot(); got != (peerSequenceStats{Lost: high - 3, Reordered: 1, Late: 1, Duplicates: 1}) {
		t.Fatalf("large jump counters: %+v", got)
	}
}

func TestPeerSequenceConcurrentCopies(t *testing.T) {
	var s peerSequence
	now := time.Now()
	const copies = 8
	var accepted atomic.Int32
	var wg sync.WaitGroup
	for range copies {
		wg.Go(func() {
			for seq := uint64(1); seq <= peerAudioCapacity; seq++ {
				if s.accept(seq, now) {
					accepted.Add(1)
				}
				s.snapshot()
			}
		})
	}
	wg.Wait()
	want := peerSequenceStats{Duplicates: (copies - 1) * peerAudioCapacity}
	if got := s.snapshot(); got != want || accepted.Load() != peerAudioCapacity {
		t.Fatalf("accepted=%d, counters=%+v", accepted.Load(), got)
	}
}
