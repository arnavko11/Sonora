#include "CAutoMix.h"
#include <algorithm>
#include <atomic>
#include <cmath>
#include <new>

// Four seconds of 48 kHz stereo per deck. The decoder never touches the
// read cursor and the render callback never waits for disk or a lock.
struct AMStream {
    static constexpr int capacity = 48000 * 4;
    std::atomic_flag rendering = ATOMIC_FLAG_INIT;
    float pcm[2][capacity];
    std::atomic<uint64_t> read{0}, written{0}, signal{0};
    std::atomic<bool> playing{false}, filtered{false};
    std::atomic<float> low{1}, mid{1}, high{1}, volume{1};
    AMGain last{1,1,1,1};
    float bass[2]{}, body[2]{};
};
static_assert(std::atomic<uint64_t>::is_always_lock_free &&
              std::atomic<float>::is_always_lock_free && std::atomic<bool>::is_always_lock_free);

AMStream *am_stream_create() { return new (std::nothrow) AMStream; }
void am_stream_destroy(AMStream *s) { delete s; }
// The serial decoder resets only its own stopped deck on a seek/reload.
void am_reset(AMStream *s) {
    while (s->rendering.test_and_set()) {}
    s->read = 0;
    s->written = 0;
    s->signal = 0;
    s->filtered = false;
    s->bass[0] = s->bass[1] = s->body[0] = s->body[1] = 0;
    s->rendering.clear();
}
int32_t am_space(AMStream *s) {
    return AMStream::capacity - int(s->written.load() - s->read.load());
}
void am_write(AMStream *s, const float *left, const float *right, int32_t frames) {
    auto start = s->written.load();
    if (frames <= 0 || frames > am_space(s)) return;
    int offset = start % AMStream::capacity;
    int first = std::min(frames, AMStream::capacity - offset);
    for (int k = 0; k < 2; ++k) {
        auto src = k ? right : left;
        std::copy_n(src, first, s->pcm[k] + offset);
        std::copy_n(src + first, frames - first, s->pcm[k]);
    }
    s->written.store(start + frames);
}
void am_play(AMStream *s, int32_t playing) { s->playing.store(playing != 0); }
uint64_t am_position(AMStream *s) { return s->read.load(); }
uint64_t am_signal_buffers(AMStream *s) { return s->signal.load(); }
int32_t am_filtered(AMStream *s) { return s->filtered.load(); }
void am_eq(AMStream *s, AMGain gain) {
    s->low = gain.low;
    s->mid = gain.mid;
    s->high = gain.high;
    s->volume = gain.gain;
}
int32_t am_render(AMStream *s, float *left, float *right, int32_t frames) {
    if (s->rendering.test_and_set()) {
        std::fill_n(left, frames, 0.f);
        std::fill_n(right, frames, 0.f);
        return 0;
    }
    auto start = s->read.load();
    int n = s->playing.load() ? std::min(frames, int(s->written.load() - start)) : 0;
    AMGain end{s->volume.load(), s->low.load(), s->mid.load(), s->high.load()};
    bool eq = end.low != 1 || end.mid != 1 || end.high != 1 ||
              s->last.low != 1 || s->last.mid != 1 || s->last.high != 1;
    constexpr float a = 0.02328653f, b = 0.3919f; // 180 and 3800 Hz at 48 kHz
    bool signal = false;
    for (int k = 0; k < 2; ++k) {
        auto dst = k ? right : left;
        for (int i = 0; i < n; ++i) {
            float t = float(i + 1) / n;
            float x = s->pcm[k][(start + i) % AMStream::capacity];
            signal |= std::abs(x) > 0.00001f;
            if (eq) {
                float low = s->last.low + t * (end.low - s->last.low);
                float mid = s->last.mid + t * (end.mid - s->last.mid);
                float high = s->last.high + t * (end.high - s->last.high);
                s->bass[k] += a * (x - s->bass[k]);
                s->body[k] += b * (x - s->body[k]);
                x = low * s->bass[k] + mid * (s->body[k] - s->bass[k]) + high * (x - s->body[k]);
            }
            dst[i] = x * (s->last.gain + t * (end.gain - s->last.gain));
        }
        std::fill(dst + n, dst + frames, 0.f);
    }
    s->last = end;
    if (signal) ++s->signal;
    if (eq && n) s->filtered = true;
    s->read.store(start + n);
    s->rendering.clear();
    return n;
}
