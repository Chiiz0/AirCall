// clang++ -std=c++17 -O3 -pthread ios/tools/AudioTimelineTests.cpp -o /tmp/aircall-timeline && /tmp/aircall-timeline
#include "../CellBridgeApp/RTC/AudioTimeline.hpp"
#include <array>
#include <cassert>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <thread>
#include <vector>

namespace {
using aircall::AudioTimeline;
using aircall::block;
using Frame = std::array<int16_t, block>;
using Clock = std::chrono::steady_clock;
constexpr int perMs = 48;
constexpr double tau = 6.283185307179586;
enum class Signal { silence, tone, ordered, envelope };
struct Stop { int atMs, lengthMs; };

int16_t sample(Signal signal, int index) {
    if (signal == Signal::silence) return 0;
    if (signal == Signal::ordered) return static_cast<int16_t>(1000 + index / 64);
    if (signal == Signal::tone) return static_cast<int16_t>(12000 * std::sin(tau * (index % 240) / 240));
    if (index % 31200 >= 26400) return 0;
    return static_cast<int16_t>((12000 * std::sin(tau * index / 277) + 3200 * std::sin(tau * index / 139))
                               * (0.6 + 0.3 * std::sin(tau * index / 12000)));
}

// The virtual clock uses single-sample resolution. Independent hardware and
// media events avoid imposing artificial 10 ms alignment on I/O callbacks.
void simulate(const char *name, Signal signal, const std::vector<int> &slices,
              const std::vector<Stop> &gaps, int phase = 0) {
    AudioTimeline line;
    std::array<int16_t, 2048> input{}, output{};
    Frame received{}, sent{};
    std::vector<double> costs;
    size_t slice = 0, gap = 0;
    int nextIO = phase, dispatched = 0, previous = 0, lastReduction = 0;
    int totalPause = 0, finalEnd = 0;
    for (auto stop : gaps) {
        totalPause += stop.lengthMs;
        finalEnd = stop.atMs + stop.lengthMs;
    }
    // Align the observation boundary to the next media tick, even for
    // hardware pauses that aren't a multiple of ten milliseconds.
    const int duration = (finalEnd + 9) / 10 * 10 + 12000;
    int initialPad = 0, initialStarve = 0, initialReduction = 0;
    uint32_t tailPad = 0, tailStarve = 0;
    uint32_t peak = 0, finalPeak = 0;
    const auto epoch = [](int t) { return uint32_t(10000 + t / perMs); };
    for (int t = 0; t < duration * perMs; t += block) {
        while (nextIO <= t) {
            if (gap < gaps.size() && nextIO >= gaps[gap].atMs * perMs) {
                nextIO += gaps[gap++].lengthMs * perMs;
                continue;
            }
            const auto now = epoch(nextIO);
            const int n = slices[slice++ % slices.size()];
            assert(n > 0 && n <= int(input.size()));
            // The microphone uses consecutive sample IDs. On resume no old
            // frame may be replayed. Missing data is a whole block of zeros.
            for (int i = 0; i < n; ++i) input[i] = 1 + (dispatched + i) % 31000;
            line.putMic(input.data(), n, now);
            dispatched += n;
            const auto before = Clock::now();
            line.play(output.data(), n, now);
            const auto after = Clock::now();
            costs.push_back(std::chrono::duration<double, std::micro>(after - before).count());
            if (signal == Signal::ordered) {
                for (int i = 0; i < n; ++i) {
                    const auto value = output[i];
                    if (value == 0) continue;
                    assert(value >= previous && value <= sample(signal, t));
                    previous = value;
                }
            }
            if (signal == Signal::silence)
                assert(std::all_of(output.begin(), output.begin() + n, [](int s){ return s == 0; }));
            nextIO += n;
            if (line.compressed != uint32_t(initialReduction)) {
                lastReduction = t / perMs;
                initialReduction = int(line.compressed);
            }
        }
        assert(!line.stalled(epoch(t), epoch(0), true, true));
        for (int i = 0; i < block; ++i) received[i] = sample(signal, t + i);
        line.putSpeaker(received.data(), epoch(t));
        line.getMic(sent.data());
        const int micStart = t - int(line.padded);
        for (int i = 0; i < block; ++i)
            assert(sent[i] == (sent[0] ? 1 + (micStart + i) % 31000 : 0));
        const auto depth = line.peakDepth.exchange(0);
        peak = std::max(peak, depth);
        if (t / perMs >= duration - 1000) finalPeak = std::max(finalPeak, depth);
        if (t == perMs * (duration - 1000)) {
            tailPad = line.padded;
            tailStarve = line.starved;
        }
        if (t == perMs * 800) {
            initialPad = int(line.padded);
            initialStarve = int(line.starved);
        }
    }
    std::sort(costs.begin(), costs.end());
    const int extraPad = int(line.padded) - initialPad;
    const int extraStarve = int(line.starved) - initialStarve;
    const int recovery = lastReduction ? lastReduction - finalEnd : 0;
    std::printf("%-18s mic fill %.1f ms, output starvation %.1f ms, compressed %.1f ms, "
                "peak %.1f ms, stable peak %.1f ms, recovered %d ms, p99 %.1f us\n", name,
                extraPad / 48., extraStarve / 48., line.compressed / 48., peak / 48.,
                finalPeak / 48., recovery, costs[costs.size() * 99 / 100]);
    assert(gap == gaps.size() && line.skipped == 0 && line.micDiscard == 0);
    assert(std::abs(extraPad - totalPause * perMs) <= block);
    assert(extraStarve <= block);
    assert(finalPeak <= 6 * block);
    assert(tailPad == line.padded && tailStarve == line.starved);
    if (gaps.empty()) {
        assert(extraPad == 0 && extraStarve <= perMs && line.compressed == 0);
    } else {
        assert(extraStarve == 0);
        assert(std::abs(int(line.compressed) - totalPause * perMs) <= 4 * block);
        assert(recovery < 4000);
        assert(line.inputGap >= 300 && line.outputGap >= 300);
    }
}

void muteAndResume() {
    AudioTimeline line;
    Frame voice{}, out;
    voice.fill(6400);
    line.putMic(voice.data(), block, 1000);
    line.flushMic();
    for (uint32_t t = 1020; t < 5000; t += 20) {
        line.idleMic(t);
        line.idleSpeaker(t);
        assert(!line.stalled(t - 1, 1000, true, true));
    }
    assert(!line.stalled(5000, 1000, true, true));
    assert(line.captured == block && !line.recentlySpeaking(5000));
    line.getMic(out.data());
    assert(out == Frame{});
    voice.fill(2800);
    line.putMic(voice.data(), block, 5000);
    line.getMic(out.data());
    assert(out == voice && line.captured == 2 * block);
    assert(line.inputGap == 20 && line.recentlySpeaking(4999));
    line.idleMic(UINT32_MAX - 19);
    line.idleSpeaker(UINT32_MAX - 19);
    assert(!line.stalled(2, UINT32_MAX - 100, true, true));
    assert(line.stalled(1100, UINT32_MAX - 100, true, true));
}

void staleData() {
    AudioTimeline line;
    Frame pcm, decoded;
    pcm.fill(1024);
    line.putSpeaker(pcm.data(), 1000);
    line.play(decoded.data(), 137, 1000); // part of a staged frame remains
    for (int i = 0; i < 85; ++i) line.putSpeaker(pcm.data(), 1010 + i * 10);
    line.play(decoded.data(), block, 1870);
    assert(decoded == Frame{} && line.skipped >= 85 * block);
    pcm.fill(2048);
    line.putSpeaker(pcm.data(), 1880);
    line.play(decoded.data(), block, 1880);
    assert(decoded == pcm);
    // The wall clock can move ahead while the media thread is preempted.
    line.putMic(pcm.data(), block, 1881);
    assert(!line.stalled(1880, 1000, true, true));
    assert(line.stalled(2882, 1000, true, true));
    assert(!line.stalled(2882, 1000, false, false));
    assert(line.recentlySpeaking(1885) && !line.recentlySpeaking(1990));
    line.flushMic();
    line.getMic(decoded.data());
    assert(decoded == Frame{});
    for (int i = 1; i <= 12; ++i) {
        pcm.fill(i);
        line.putMic(pcm.data(), block, 2900 + i * 10);
    }
    line.getMic(decoded.data());
    assert(decoded[0] == 10 && line.micDiscard == 9 * block);
    line.play(decoded.data(), 56, 3200);
    line.putMic(pcm.data(), block, 3210);
    line.putSpeaker(pcm.data(), 3210);
    line.reset();
    line.getMic(decoded.data());
    assert(decoded == Frame{});
    line.play(decoded.data(), block, 3220);
    assert(decoded == Frame{});
}

void concurrentQueue() {
    // Exercise wrapped writes and reads at different chunk sizes under
    // genuine concurrency. Timing assertions belong in the virtual clock.
    aircall::Samples<8192> queue;
    constexpr int total = 4000000;
    std::thread producer([&] {
        std::array<int16_t, 997> chunk;
        for (int cursor = 0; cursor < total;) {
            const int n = std::min(total - cursor, int(chunk.size()));
            for (int i = 0; i < n; ++i) chunk[i] = (cursor + i) % 30000;
            while (!queue.push(chunk.data(), n)) std::this_thread::yield();
            cursor += n;
        }
    });
    Frame chunk;
    for (int cursor = 0; cursor < total;) {
        const int n = std::min(total - cursor, block);
        while (queue.size() < n) std::this_thread::yield();
        queue.peek(chunk.data(), n);
        queue.skip(n);
        for (int i = 0; i < n; ++i) assert(chunk[i] == (cursor + i) % 30000);
        cursor += n;
    }
    producer.join();
    assert(queue.size() == 0);
}
} // namespace

int main() {
    std::setvbuf(stdout, nullptr, _IONBF, 0);
    simulate("20 ms aligned", Signal::ordered, {960}, {});
    simulate("512 samples", Signal::ordered, {512}, {}, 77);
    simulate("variable slices", Signal::ordered, {256, 441, 512, 997, 1024, 960}, {}, 155);
    simulate("silence pause", Signal::silence, {960}, {{1200, 300}});
    simulate("tone pause", Signal::tone, {960}, {{1200, 300}});
    simulate("ordered pause", Signal::ordered, {960}, {{1200, 300}});
    simulate("irregular pause", Signal::ordered, {441, 512, 1024}, {{1200, 308}}, 221);
    simulate("envelope pause", Signal::envelope, {960}, {{1200, 308}});
    simulate("repeated pauses", Signal::ordered, {960}, {{1200, 300}, {2000, 80}, {3100, 180}});
    staleData();
    muteAndResume();
    concurrentQueue();
}
