#pragma once
#include <algorithm>
#include <array>
#include <atomic>
#include <cstdint>
#include <cstring>
#include "SpeechCatchUp.hpp"

namespace aircall {
constexpr int block = 480; // 10 ms at the fixed mono client format
static_assert(std::atomic<uint32_t>::is_always_lock_free);

// One producer, one consumer. Only the consumer skips stale data. Never
// overwrite buffers that a real-time AudioUnit callback might still be reading.
template<int N> class Samples {
    std::array<int16_t, N> pcm{};
    std::atomic<uint32_t> read{0}, written{0};
public:
    static_assert((N & (N-1)) == 0);
    int size() const { return int(written.load(std::memory_order_acquire) - read.load(std::memory_order_acquire)); }
    bool push(const int16_t *src, int n) {
        if (n > N - size()) return false;
        auto end = written.load(std::memory_order_relaxed);
        int at = end % N, part = std::min(n, N - at);
        std::copy_n(src, part, pcm.data()+at);
        std::copy_n(src+part, n-part, pcm.data());
        written.store(end+n, std::memory_order_release);
        return true;
    }
    void peek(int16_t *dst, int n) const {
        int at = read.load(std::memory_order_relaxed) % N, part = std::min(n, N - at);
        std::copy_n(pcm.data()+at, part, dst);
        std::copy_n(pcm.data(), n-part, dst+part);
    }
    void skip(int n) { read.store(read.load(std::memory_order_relaxed)+n, std::memory_order_release); }
    void clear() { read.store(written.load(std::memory_order_acquire), std::memory_order_release); }
    void reset() { read = 0; written = 0; } // both sides stopped
};

inline void raise(std::atomic<uint32_t>& peak, uint32_t value) {
    auto prev = peak.load(std::memory_order_relaxed);
    while (value > prev && !peak.compare_exchange_weak(prev, value, std::memory_order_relaxed)) {}
}
inline bool voiced(const int16_t *pcm, int n) {
    int64_t sum = 0;
    for (int i=0;i<n;i++) sum += int64_t(pcm[i])*pcm[i];
    return sum > int64_t(n)*180*180;
}

// VPIO and WebRTC run on different clocks. The unit can disappear briefly
// while the media thread continues advancing both directions at 10 ms/tick.
class AudioTimeline {
    Samples<8192> mic;
    Samples<32768> speaker;
    SpeechCatchUp shrink{};
    int16_t staged[block]{};
    int offset = block;
    int maxSlice = block;
    bool reducing = false;

    std::atomic<bool> expired{false};
    std::atomic<uint32_t> inputAt{0}, outputAt{0};
    std::atomic<uint32_t> lastSpeech{0};
    static void touch(std::atomic<uint32_t>& prior, std::atomic<uint32_t>& peak, uint32_t now) {
        auto last = prior.exchange(now);
        if (last) raise(peak, now-last);
    }
public:
    std::atomic<uint32_t> captured{0}, padded{0}, micDiscard{0}, skipped{0}, compressed{0};
    std::atomic<uint32_t> inputGap{0}, outputGap{0}, starved{0}, peakDepth{0}, tickGap{0};
    void reset() {
        mic.reset(); speaker.reset(); offset = maxSlice = block;
        shrink = {}; reducing = false; expired = false;
        inputAt = outputAt = lastSpeech = 0;
    }
    // Called only from the VPIO record callback.
    void putMic(const int16_t *pcm, int n, uint32_t now) {
        touch(inputAt, inputGap, now);
        captured += n;
        if (voiced(pcm,n)) lastSpeech = now;
        if (!mic.push(pcm,n)) micDiscard += n;
    }
    void idleMic(uint32_t now) { inputAt = now; }
    void idleSpeaker(uint32_t now) { outputAt = now; }
    void flushMic() { mic.clear(); }
    // Called once per media tick. Never repeat microphone audio.
    void getMic(int16_t *pcm) {
        int n = mic.size();
        if (n > block*8) { mic.skip(n-block*3); micDiscard += n-block*3; n = block*3; }
        if (n >= block) {
            mic.peek(pcm,block); mic.skip(block);
        } else {
            std::fill_n(pcm,block,0); padded += block;
        }
    }
    void putSpeaker(const int16_t *pcm, uint32_t now) {
        if (voiced(pcm,block)) lastSpeech = now;
        if (!speaker.push(pcm,block)) { skipped += block; expired = true; }
        raise(peakDepth,speaker.size());
    }
    bool recentlySpeaking(uint32_t now) const {
        uint32_t t = lastSpeech.load();
        return t && int32_t(now-t) < 60;
    }
    bool stalled(uint32_t now, uint32_t started, bool recording, bool playing) const {
        auto stale = [=](uint32_t t){ return int32_t(now-(t?t:started)) > 1000; };
        return (recording && stale(inputAt)) || (playing && stale(outputAt));
    }
    // VPIO output, arbitrary slice sizes. Retain voice through a normal
    // route change. Discard a stale queue only after a prolonged outage.
    void play(int16_t *out, int n, uint32_t now) {
        touch(outputAt, outputGap, now);
        if (expired.exchange(false)) {
            int stale = speaker.size();
            speaker.skip(stale); skipped += stale; offset = block; reducing = false; shrink = {};
        }
        // A small slice can be followed by a much larger one. Preserve
        // that headroom during catch-up even across a change of route.
        maxSlice = std::max(maxSlice,std::min(n,3*block));
        const int headroom = std::max(0,maxSlice-n);
        const int reserve = std::max(maxSlice, n);
        while (n > 0) {
            if (offset == block) {
                int queued = speaker.size();
                if (queued < block) {
                    // Partial overlap-add may leave less than one block.
                    // Consume that tail before inserting any silence.
                    int partial = std::min(queued,n);
                    if (partial) { speaker.peek(out,partial); speaker.skip(partial); }
                    std::fill_n(out+partial,n-partial,0);
                    starved += n-partial;
                    return;
                }
                // Start catch-up well outside normal callback jitter. Leave
                // enough queued for the remainder of this slice and one tick.
                if (queued > reserve + 3*block) reducing = true;
                int extra = std::clamp(queued - n - block - headroom, 0, block);
                if (!extra) reducing = false;
                int used = block;
                if (reducing) {
                    int16_t window[2*block];
                    speaker.peek(window,block+extra);
                    used = shrink.render(window,block+extra,staged);
                    compressed += used-block;
                } else {
                    shrink = {};
                    speaker.peek(staged,block);
                }
                speaker.skip(used); offset = 0;
            }
            int count = std::min(n,block-offset);
            std::copy_n(staged+offset,count,out);
            out += count; n -= count; offset += count;
        }
    }
};
} // namespace aircall
