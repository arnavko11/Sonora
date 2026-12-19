#pragma once
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

// One bounded mono window. Period and phase describe the local beat grid.
typedef struct {
    double bpm, phase, confidence, rms, cue;
    int32_t camelot; // 1...12 minor, 13...24 major, 0 unknown
} AMWindow;
AMWindow am_analyze(const float *mono, int32_t count, double sampleRate, int32_t intro);
typedef struct {
    float gain, low, mid, high;
} AMGain;
AMGain am_gain(float progress, int32_t incoming, int32_t swap);
#ifdef __cplusplus
}
#endif

#ifdef __APPLE__
#include <MediaToolbox/MTAudioProcessingTap.h>
#ifdef __cplusplus
extern "C" {
#endif
MTAudioProcessingTapRef _Nullable am_create_tap(void) CF_RETURNS_RETAINED;
void am_eq(MTAudioProcessingTapRef _Nonnull tap, AMGain gain);
#ifdef __cplusplus
}
#endif
#endif
