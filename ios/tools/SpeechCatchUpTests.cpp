// clang++ -std=c++17 -O3 ios/tools/SpeechCatchUpTests.cpp -o /tmp/catch-up && /tmp/catch-up
#include "../CellBridgeApp/RTC/SpeechCatchUp.hpp"
#include <array>
#include <cassert>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <random>
#include <vector>

using aircall::SpeechCatchUp;
using Frame = std::array<int16_t, 480>;
using Window = std::array<int16_t, 960>;
constexpr double tau = 6.283185307179586;

static void bounds() {
    std::mt19937 random(200103);
    SpeechCatchUp separate, inplace;
    for (int count = 480; count <= 960; ++count) {
        // Size each allocation exactly, so sanitizers can detect a read
        // beyond the lookahead even if output itself has the correct size.
        std::vector<int16_t> input(count);
        for (int scenario = 0; scenario < 8; ++scenario) {
            for (int i = 0; i < count; ++i) {
                switch (scenario) {
                case 0: input[i] = 0; break;
                case 1: input[i] = INT16_MIN; break;
                case 2: input[i] = i % 2 ? INT16_MIN : INT16_MAX; break;
                case 3: input[i] = i < 470 ? 24576 : 0; break;
                case 4: input[i] = i < 464 ? 24576 : 0; break;
                case 5: input[i] = i > 155 && i < 288 ? 0 : 1234; break;
                case 6: input[i] = int(random() % 71) - 35; break;
                default: input[i] = int(random() % 65536) - 32768;
                }
            }
            Frame out;
            auto alias = input;
            const int n = separate.render(input.data(), count, out.data());
            const int m = inplace.render(alias.data(), count, alias.data());
            assert(n >= 480 && n <= count && n == m);
            assert(std::equal(out.begin(), out.end(), alias.begin()));
            if (count == 480) assert(std::equal(out.begin(), out.end(), input.begin()));
            if (scenario == 0 || scenario == 6) assert(n == count);
            if (scenario == 1) assert(std::all_of(out.begin(), out.end(), [](int x) { return x == INT16_MIN; }));
        }
    }
}

static void attacks() {
    Window input{};
    Frame out;
    SpeechCatchUp shaper;
    for (int i = 0; i < 960; ++i) {
        input.fill(150);
        input[i] = 30000;
        const int n = shaper.render(input.data(), 960, out.data());
        assert(n == 480 && std::equal(out.begin(), out.end(), input.begin()));
    }
    input.fill(0);
    for (int i = 360; i < 960; ++i) input[i] = static_cast<int16_t>(i * 20);
    const int n = shaper.render(input.data(), 960, out.data());
    assert(n > 780 && n <= 840);
    for (int i = 360; i < n; ++i) assert(out[i + 480 - n] == input[i]);
}

// Add a 300 ms backlog to an otherwise balanced 10 ms capture/playout loop.
template<typename Signal>
static int recovery(const char *name, Signal signal, bool exactPitch = false) {
    SpeechCatchUp shaper;
    int consumed = 0, debt = 14400;
    Window in;
    Frame out;
    for (int tick = 1; tick <= 3000; ++tick) {
        for (int i = 0; i < 960; ++i) in[i] = signal(consumed + i);
        const int count = 480 + std::min(debt, 480);
        const int n = shaper.render(in.data(), count, out.data());
        assert(n >= 480 && n <= count);
        if (exactPitch) {
            // Matching whole periods must keep phase continuous.
            for (int i = 0; i < 480; ++i) assert(out[i] == signal((tick - 1) * 480 + i));
            assert(consumed + n - tick * 480 <= tick * 72);
        }
        debt -= n - 480;
        consumed += n;
        if (debt == 0) {
            std::printf("%s: %d ms to clear 300 ms\n", name, tick * 10);
            return tick * 10;
        }
    }
    assert(false && "failed to recover");
    return 0;
}

static int16_t sine(int i, int period) {
    return static_cast<int16_t>(14000 * std::sin(tau * (i % period) / period));
}

static void bench() {
    const int ticks = 30000;
    Window in;
    Frame out;
    SpeechCatchUp shaper;
    for (int i = 0; i < 960; ++i) in[i] = sine(i, 231);
    int64_t check = 0;
    const auto start = std::chrono::steady_clock::now();
    for (int i = 0; i < ticks; ++i) {
        in[i % 960] = sine(i, 231);
        check += shaper.render(in.data(), 960, out.data());
        check += out[i % 480];
    }
    const auto end = std::chrono::steady_clock::now();
    const auto us = std::chrono::duration<double, std::micro>(end - start).count();
    std::printf("full lookahead: %.2f us per 10 ms frame, checksum %lld\n", us / ticks, (long long)check);
}

int main() {
    bounds();
    attacks();
    assert(recovery("silence", [](int) { return 0; }) == 300);
    assert(recovery("100 Hz", [](int i) { return sine(i, 480); }, true) == 2000);
    assert(recovery("200 Hz", [](int i) { return sine(i, 240); }, true) == 2000);
    assert(recovery("mixed speech envelope", [](int i) -> int16_t {
        const int pos = i % 31200;
        if (pos >= 26400) return 0;
        return static_cast<int16_t>((sine(i, 277) + sine(i, 139) / 3) *
                                    (0.6 + 0.3 * std::sin(tau * i / 12000)));
    }) < 2000);
    bench();
}
