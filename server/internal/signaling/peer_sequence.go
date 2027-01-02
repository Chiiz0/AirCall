package signaling

import (
	"sync"
	"time"
)

type peerSequenceStats struct {
	// Lost counts gaps up to the highest sequence seen, starting at 1.
	// Accepting a reordered frame repairs a gap. Late drops remain lost.
	Lost       uint64 `json:"lost"`
	Reordered  uint64 `json:"reordered"`
	Late       uint64 `json:"late"`
	Duplicates uint64 `json:"duplicates"`
}

// One sequence per call direction, shared across both transports. Bit zero
// marks the highest sequence seen. Older copies outside the 64-bit history
// are always rejected as late, even if we once accepted the original.
type peerSequence struct {
	mu       sync.Mutex
	highest  uint64
	seen     uint64
	gapSince [peerAudioCapacity]time.Time
	stats    peerSequenceStats
}

func (s *peerSequence) accept(seq uint64, now time.Time) bool {
	if seq == 0 {
		return false
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	if seq > s.highest {
		step := seq - s.highest
		s.stats.Lost += step - 1
		// Only the newest few gaps can still be played. Each records when
		// it first became visible, even if newer frames keep arriving.
		for back := uint64(1); back < step && back < peerAudioCapacity; back++ {
			s.gapSince[(seq-back)%peerAudioCapacity] = now
		}
		s.seen = s.seen<<step | 1
		s.highest = seq
		return true
	}

	back := s.highest - seq
	bit := uint64(1) << back // zero for distances of 64 or more
	if s.seen&bit != 0 {
		s.stats.Duplicates++
		return false
	}
	s.seen |= bit
	if back >= peerAudioCapacity || now.Sub(s.gapSince[seq%peerAudioCapacity]) >= peerAudioMaxAge {
		s.stats.Late++
		return false
	}
	s.stats.Lost--
	s.stats.Reordered++
	return true
}

func (s *peerSequence) snapshot() peerSequenceStats {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.stats
}
