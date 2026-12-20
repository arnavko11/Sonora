#pragma once
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

// One bounded mono window. Period and phase describe the local beat grid.
typedef struct {
    double bpm, phase, confidence, rms, cue;
    double boundary, contrast, loudRMS; // beat-aligned change between sections
    double audible, edgeRMS; // audible edge and level in the adjacent second
    double barCue; // local bar accent supported by adjacent bars
    double accent; // transient near a grid beat, zero if unreliable
    int32_t camelot; // 1...12 minor, 13...24 major, 0 unknown
} AMWindow;
#ifdef __APPLE__
AMWindow am_analyze(const float * _Nullable mono, int32_t count, double sampleRate, int32_t intro);
#else
AMWindow am_analyze(const float *mono, int32_t count, double sampleRate, int32_t intro);
#endif
typedef struct {
    float gain, low, mid, high;
} AMGain;
AMGain am_gain(float progress, int32_t incoming, int32_t swap);

// Single producer (decoder) and single consumer (audio render thread).
typedef struct AMStream AMStream;
#ifdef __APPLE__
#pragma clang assume_nonnull begin
AMStream * _Nullable am_stream_create(void);
#else
AMStream *am_stream_create(void);
#endif
void am_stream_destroy(AMStream *stream);
void am_reset(AMStream *stream);
int32_t am_space(AMStream *stream);
void am_write(AMStream *stream, const float *left, const float *right, int32_t frames);
int32_t am_render(AMStream *stream, float *left, float *right, int32_t frames);
void am_play(AMStream *stream, int32_t playing);
uint64_t am_position(AMStream *stream);
uint64_t am_signal_buffers(AMStream *stream);
int32_t am_filtered(AMStream *stream);
void am_eq(AMStream *stream, AMGain gain);
#ifdef __APPLE__
#pragma clang assume_nonnull end
#endif
#ifdef __cplusplus
}
#endif
