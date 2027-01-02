#pragma once

#include <algorithm>
#include <cstdint>

namespace aircall {

// One instance per playout stream. The caller owns the FIFO and passes only
// the excess above its normal reserve as lookahead. 48 kHz, mono, signed PCM.
struct SpeechCatchUp {
    // available is 480...960. Writes exactly 480 samples, returns how many
    // samples to remove from the FIFO. Exact in-place rendering is supported.
    int render(const int16_t *input, int available, int16_t *output) noexcept {
        const int extra = available - frame;
        if (extra == 0) {
            credit = 0;
            return copy(input, output);
        }

        // Permit skipping even a full period of a low voice, but debit the
        // entire period. Long-term speech speed-up is bounded at 15%.
        credit = std::min(frame - 1, credit) + 72;
        int quiet = 0, longest = 0, start = 0;
        int64_t energy = 0, peak = 0, tile = 0, loudest = 0, difference = 0;
        for (int i = 0; i < available; ++i) {
            const int64_t x = input[i];
            const int64_t power = x * x;
            quiet = power <= 48 * 48 ? quiet + 1 : 0;
            if (quiet > longest && i + 1 - quiet <= frame - 16) {
                longest = quiet;
                start = i + 1 - quiet;
            }
            energy += power;
            peak = std::max(peak, power);
            tile += power;
            if (i % 48 == 47 || i + 1 == available) {
                loudest = std::max(loudest, tile);
                tile = 0;
            }
            if (i) {
                const int64_t dx = x - input[i - 1];
                difference += dx * dx;
            }
        }

        // Shorten only the quiet run, including its crossfade. A syllable
        // starting just after a pause must come through intact.
        if (longest >= 64) {
            const int skip = std::min(extra, longest - 16);
            credit = 0;
            return splice<16>(input, output, start, skip);
        }

        // Protect sharp attacks and isolated high-amplitude events. Do not
        // use accumulated credit to take a big bite from the following onset.
        if (peak * available > 24 * energy || loudest * available > 4 * 48 * energy) {
            credit = 0;
            return copy(input, output);
        }

        // Find a similar waveform in the lookahead. Compare both shape and
        // amplitude using squared error divided by the two windows' energy.
        // Search in 4-sample steps, then refine around the best candidate.
        int period = 0;
        double best = 2.0;
        auto consider = [&](int shift) {
            int64_t error = 0, norm = 0;
            for (int i = left; i < left + overlap; ++i) {
                const int64_t a = input[i], b = input[i + shift];
                error += (a - b) * (a - b);
                norm += a * a + b * b;
            }
            // Prefer the first period over its multiples on near ties.
            const double cost = double(error) / double(norm + 1) + shift * 0.00001;
            if (cost < best) {
                best = cost;
                period = shift;
            }
        };
        for (int s = 80; s <= extra; s += 4) consider(s);
        const int coarse = period;
        if (coarse) {
            for (int s = coarse - 3; s <= std::min(extra, coarse + 3); ++s) consider(s);
        }
        if (best < 0.15) {
            if (period > credit) return copy(input, output);
            credit -= period;
            return splice<overlap>(input, output, left, period);
        }

        // Unvoiced sounds have no reliable pitch. Use a small overlap-add
        // step for those. For a residual shorter than a pitch period, use a
        // gentle linear rate adjustment of at most 2% until the debt is gone.
        if (difference * 8 > energy && extra >= 48) {
            credit -= 48;
            return splice<overlap>(input, output, left, 48);
        }
        const int skip = std::min(extra, 9);
        credit -= skip;
        for (int i = 0; i < frame; ++i) {
            const int index = i + i * skip / (frame - 1);
            const int weight = i * skip % (frame - 1);
            const int a = input[index];
            const int b = weight ? input[index + 1] : a;
            output[i] = static_cast<int16_t>(a + (b - a) * weight / (frame - 1));
        }
        return frame + skip;
    }

private:
    static constexpr int frame = 480, overlap = 256, left = (frame - overlap) / 2;
    int credit = 0;

    static int copy(const int16_t *in, int16_t *out) noexcept {
        if (in != out) std::copy_n(in, frame, out);
        return frame;
    }

    template<int fade>
    static int splice(const int16_t *in, int16_t *out, int offset, int skip) noexcept {
        for (int i = 0; i < offset; ++i) out[i] = in[i];
        for (int i = 0; i < fade; ++i) {
            const int a = in[offset + i], b = in[offset + i + skip];
            out[offset + i] = static_cast<int16_t>(a + (b - a) * i / fade);
        }
        for (int i = offset + fade; i < frame; ++i) out[i] = in[i + skip];
        return frame + skip;
    }
};

} // namespace aircall
