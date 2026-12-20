// Adapted from AutoMix Engine, see SonoraKit/AutoMix-LICENSE.txt.
#include "CAutoMix.h"
#include "crossfader.h"
#include <algorithm>
#include <cmath>
#include <numeric>
#include <vector>

namespace {
// AutoMix KeyDetector: Krumhansl-Kessler profiles and Camelot mapping.
// Sample 16 Hann-windowed frames with a bank of Goertzel filters instead
// of evaluating the upstream quadratic DFT at every frequency.
int key(const float *x, int n, double sr) {
    constexpr float profiles[][12] = {
        {6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17},
        {6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88}};
    constexpr int wheel[][12] = {{5, 12, 7, 2, 9, 4, 11, 6, 1, 8, 3, 10},
                                 {8, 3, 10, 5, 12, 7, 2, 9, 4, 11, 6, 1}};
    double chroma[12] = {};
    const int size = int(sr * .25);
    std::vector<float> window(size), frame(size);
    for (int i = 0; i < size; i++)
        window[i] = .5 - .5 * cos(2 * M_PI * i / (size - 1));
    for (int k = 0; k < 16; ++k) {
        int offset = k * (n - size) / 15;
        for (int i = 0; i < size; ++i)
            frame[i] = window[i] * x[offset + i];
        for (int note = 43; note < 84; ++note) {
            double a = 2 * cos(2 * M_PI * 440 * exp2((note - 69) / 12.) / sr);
            double p = 0, q = 0;
            for (float sample : frame) {
                double v = sample + a * p - q;
                q = p;
                p = v;
            }
            chroma[note % 12] += sqrt(std::max(0., p * p + q * q - a * p * q));
        }
    }
    double mean = std::accumulate(chroma, chroma + 12, 0.) / 12;
    int result = 0;
    double best = .45;
    for (int mode = 0; mode < 2; ++mode) {
        auto profile = profiles[mode];
        double avg = std::accumulate(profile, profile + 12, 0.) / 12;
        for (int shift = 0; shift < 12; ++shift) {
            double dot = 0, xx = 0, yy = 0;
            for (int i = 0; i < 12; ++i) {
                double c = chroma[(i + shift) % 12] - mean, p = profile[i] - avg;
                dot += c * p;
                xx += c * c;
                yy += p * p;
            }
            double score = dot / sqrt(xx * yy + 1e-15);
            if (score > best) {
                best = score;
                result = wheel[mode][shift] + 12 * mode;
            }
        }
    }
    return result;
}
} // namespace

AMWindow am_analyze(const float *x, int32_t n, double sr, int32_t intro) {
    AMWindow out{};
    if (!x || !(sr >= 4000 && sr <= 48000) || n < sr * 4 || n > sr * 30)
        return out;
    int hop = int(round(sr * .01)), count = n / hop;
    std::vector<double> energy(count), bass(count), flux(count);
    double sum = 0;
    double low = 0, mid = 0, previous[3] = {};
    double bassPole = 1 - exp(-2 * M_PI * 160 / sr), treblePole = 1 - exp(-2 * M_PI * 1600 / sr);
    for (int i = 0; i < count; ++i) {
        double power = 0, bands[3] = {};
        for (int j = 0; j < hop; ++j) {
            float v = x[i * hop + j];
            power += v * v;
            low += bassPole * (v - low);
            mid += treblePole * (v - mid);
            bands[0] += low * low;
            bands[1] += (mid - low) * (mid - low);
            bands[2] += (v - mid) * (v - mid);
        }
        sum += power;
        energy[i] = sqrt(power / hop);
        bass[i] = bands[0] / hop;
        for (int k = 0; k < 3; ++k) {
            double level = sqrt(bands[k] / hop);
            if (i)
                flux[i] += std::max(0., level - previous[k]);
            previous[k] = level;
        }
    }
    if (!std::isfinite(sum))
        return {};
    out.rms = sqrt(sum / (hop * count));
    if (out.rms < .0005)
        return out;
    // Ignore isolated clicks when locating the first/last audible material.
    // Keep a short safety margin for soft attacks and reverb tails.
    const double dt = hop / sr;
    const double threshold = std::max(.0001, out.rms * .015);
    int run = 0;
    for (int k = 0; k < count; ++k) {
        int i = intro ? k : count - 1 - k;
        run = energy[i] > threshold ? run + 1 : 0;
        if (run < 4) continue;
        int trim = std::clamp(k - 10, 0, int(6 / dt));
        int edge = intro ? trim : count - trim;
        out.audible = edge * dt;
        int begin = intro ? edge : std::max(0, edge - 100);
        int end = intro ? std::min(count, edge + 100) : edge;
        double power = 0;
        for (int j = begin; j < end; ++j) power += energy[j] * energy[j];
        out.edgeRMS = sqrt(power / (end - begin));
        break;
    }
    if (run < 4) return out;
    out.camelot = key(x, n, sr);
    // Normalized autocorrelation of half-wave onset flux. Penalize longer
    // multiples of the same beat and interpolate the peak for fractional BPM.
    double avg = std::accumulate(flux.begin(), flux.end(), 0.) / count;
    for (auto &v : flux)
        v = std::max(0., v - avg);
    auto raw = flux;
    for (int i = 1; i < count - 1; ++i)
        flux[i] = raw[i] + .5 * (raw[i - 1] + raw[i + 1]);
    // Remove the noise floor before comparing lags. Uncorrelated
    // envelopes otherwise score highly at every tempo.
    const double baseline = std::accumulate(flux.begin(), flux.end(), 0.) / count;
    double corr[103] = {};
    int lag = 32;
    for (int d = 31; d <= 101; ++d) {
        double dot = 0, aa = 0, bb = 0;
        for (int i = d; i < count; ++i) {
            double a = flux[i] - baseline, b = flux[i - d] - baseline;
            dot += a * b;
            aa += a * a;
            bb += b * b;
        }
        corr[d] = dot / sqrt(aa * bb + 1e-14);
        if (d >= 32 && d <= 100 && corr[d] > corr[lag] + .025)
            lag = d;
    }
    if (lag >= 64) {
        int half = lag / 2;
        if (corr[half + 1] > corr[half])
            ++half;
        if (corr[half] > .62 * corr[lag])
            lag = half;
    }
    double left = corr[lag - 1], right = corr[lag + 1], center = corr[lag];
    // Require a stronger peak when fewer onsets are available.
    out.confidence = std::min(1., center * sqrt(count / 450.));
    if (out.confidence < .25)
        return out;
    double period =
        lag + std::clamp(.5 * (right - left) / std::max(1e-8, 2 * center - left - right), -.5, .5);
    double best = 0, phase = 0;
    double estimate = period;
    for (double candidate = estimate - .5; candidate <= estimate + .51; candidate += .1)
        for (int i = 0; i < candidate; ++i) {
            double score = 0;
            for (double t = i; t < count - 2; t += candidate) {
                int b = int(round(t));
                score += flux[b] + .5 * (flux[std::max(0, b - 1)] + flux[b + 1]);
            }
            if (score > best) {
                best = score;
                phase = i;
                period = candidate;
            }
        }
    // Fit actual nearby onsets across the window to reduce accumulated drift.
    double sx = 0, sy = 0, sxx = 0, sxy = 0, hits = 0;
    for (int i = 0; phase + i * period < count; ++i) {
        int b = int(round(phase + i * period));
        auto end = flux.begin() + std::min(count, b + 6);
        auto peak = std::max_element(flux.begin() + std::max(0, b - 5), end);
        if (*peak <= avg * .5)
            continue;
        double y = peak - flux.begin();
        sx += i;
        sy += y;
        sxx += i * i;
        sxy += i * y;
        ++hits;
    }
    if (hits < 5 || hits < .45 * count / period)
        return out;
    period = (hits * sxy - sx * sy) / (hits * sxx - sx * sx);
    phase = fmod((sy - sx * period) / hits + period, period);
    if (phase > period - 1)
        phase = 0;
    out.phase = phase * hop / sr;
    out.bpm = 60 * sr / (period * hop);
    // Look for a sustained change across a beat, not just one quiet hit.
    // Compare two bars on each side. Both bars must support the change.
    struct Bar { double rms, low; };
    auto bar = [&](double start) {
        int first = int(round(start)), last = int(round(start + 4 * period));
        double power = 0, lowPower = 0;
        for (int i = first; i < last; ++i) {
            power += energy[i] * energy[i];
            lowPower += bass[i];
        }
        return Bar{sqrt(power / (last - first)), sqrt(lowPower / (last - first))};
    };
    for (double t = phase + 8 * period; t + 8 * period <= count; t += period) {
        Bar a = bar(t - 8 * period), b = bar(t - 4 * period);
        Bar c = bar(t), d = bar(t + 4 * period);
        if (intro) {
            std::swap(a, d);
            std::swap(b, c);
        }
        double loud = std::min(a.rms, b.rms);
        if (loud < .55 * out.rms) continue;
        double drop = 1 - std::max(c.rms, d.rms) / loud;
        double bassDrop = 1 - std::max(c.low, d.low) / std::max(.0001, std::min(a.low, b.low));
        if (drop < .12 || bassDrop < 0) continue;
        double strength = .7 * drop + .3 * bassDrop;
        if (strength > out.contrast) {
            out.contrast = strength;
            out.boundary = t * hop / sr;
            out.loudRMS = loud;
        }
    }
    // A mastered track may change phrases without a big drop in RMS.
    // Look for an attack repeated at the same beat in neighbouring bars.
    // Keep the anchor local to this grid, away from silence and the edges.
    auto attack = [&](double beat) {
        int i = int(round(beat));
        auto first = flux.begin() + std::max(0, i - 4);
        auto last = flux.begin() + std::min(count, i + 5);
        return *std::max_element(first, last);
    };
    double bestBar = 0;
    for (double t = phase + 8 * period; t + 8 * period <= count; t += period) {
        const double center = attack(t);
        const double neighbours = std::min(attack(t - 4 * period), attack(t + 4 * period));
        if (center < avg || neighbours < .5 * avg) continue;
        const Bar before = bar(t - 4 * period), after = bar(t);
        if (std::min(before.rms, after.rms) < .35 * out.rms) continue;
        const double change = (intro ? 1 : -1) * (after.low - before.low) /
                              (.0001 + before.low + after.low);
        const double support = std::min(center, 2 * neighbours) + neighbours;
        const double score = support * (1 + .6 * change) / (1 + 2 * std::abs(t / count - .5));
        if (score > bestBar) {
            bestBar = score;
            out.barCue = t * dt;
        }
    }
    // TransitionPointFinder energy, phrase, position and trend scoring.
    // Pick an audible grid cue for a long blend and an actual transient
    // for one-beat exchanges. Leave enough audio on each side of the hit.
    double strongest = 0;
    double lowest = 1e9;
    for (int i = 0; phase + i * period < count; ++i) {
        double t = phase + i * period;
        double distance = intro ? t * dt - out.audible : out.audible - t * dt;
        if (distance >= .55 && distance <= 4 && avg > 0) {
            int radius = int(.04 / dt);
            auto begin = flux.begin() + std::max(0, int(t) - radius);
            auto end = flux.begin() + std::min(count, int(t) + radius + 1);
            auto peak = std::max_element(begin, end);
            double score = *peak / (1 + .4 * distance);
            if (*peak >= 2 * avg && score > strongest) {
                strongest = score;
                out.accent = (peak - flux.begin()) * dt;
            }
        }
        if (distance < 0 || distance > 2)
            continue;
        int b = int(t);
        double e = energy[b] / (3 * out.rms);
        double trend =
            (energy[std::min(count - 1, b + 25)] - energy[std::max(0, b - 25)]) / (3 * out.rms);
        double score = .35 * std::min(e, 1.) + .3 * (i % 4 != 0) + .15 * distance +
                       .2 * std::clamp((intro ? -trend : trend), -1., 1.);
        if (score < lowest) {
            lowest = score;
            out.cue = t * hop / sr;
        }
    }
    return out;
}

AMGain am_gain(float progress, int32_t incoming, int32_t swap) {
    automix::Crossfader fader;
    fader.set_position(2 * progress - 1);
    float a, b;
    fader.get_volumes(a, b);
    AMGain g{std::max(0.f, incoming ? b : a), 1, 1, 1};
    if (swap) {
        automix::MixParams p;
        fader.set_curve(automix::Crossfader::CurveType::EQSwap);
        fader.get_mix_params(p);
        // Soften the DJ kill curves for recorded albums.
        g.low = powf(10, (incoming ? p.eq_low_b : p.eq_low_a) / 80);
        g.mid = powf(10, (incoming ? p.eq_mid_b : p.eq_mid_a) / 160);
        g.high = powf(10, (incoming ? p.eq_high_b : p.eq_high_a) / 200);
    }
    return g;
}
