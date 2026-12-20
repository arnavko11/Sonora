#ifdef __APPLE__
#include "CAutoMix.h"
#include <atomic>
#include <cmath>
#include <new>

namespace {
// Only the render thread touches the filter history. Gain targets come from
// the transport. No locks, buffer allocation or Swift calls in process().
struct Channel {
    float bass = 0, body = 0;
};
struct Filter {
    std::atomic<float> low{1}, mid{1}, high{1};
    float a = 0, b = 0;
    Channel channels[8]{};
    AMGain last{1, 1, 1, 1};
    bool enabled = false;
    std::atomic<uint64_t> signalBuffers{0};
    std::atomic<bool> filtered{false};
};
static_assert(std::atomic<uint64_t>::is_always_lock_free);
static_assert(std::atomic<float>::is_always_lock_free);

Filter *state(MTAudioProcessingTapRef tap) {
    return static_cast<Filter *>(MTAudioProcessingTapGetStorage(tap));
}
void init(MTAudioProcessingTapRef, void *client, void **storage) { *storage = client; }
void destroy(MTAudioProcessingTapRef tap) { delete state(tap); }
void prepare(MTAudioProcessingTapRef tap, CMItemCount, const AudioStreamBasicDescription *fmt) {
    auto &s = *state(tap);
    s.enabled = fmt->mFormatID == kAudioFormatLinearPCM &&
                (fmt->mFormatFlags & kAudioFormatFlagIsFloat) && fmt->mBitsPerChannel == 32 &&
                fmt->mChannelsPerFrame <= 8 && fmt->mSampleRate > 0;
    if (!s.enabled)
        return;
    s.a = 1 - exp(-2 * M_PI * 180 / fmt->mSampleRate);
    s.b = 1 - exp(-2 * M_PI * 3800 / fmt->mSampleRate);
    for (auto &c : s.channels)
        c = {};
}
void process(MTAudioProcessingTapRef tap, CMItemCount requested, MTAudioProcessingTapFlags,
             AudioBufferList *buffers, CMItemCount *frames, MTAudioProcessingTapFlags *flags) {
    if (MTAudioProcessingTapGetSourceAudio(tap, requested, buffers, flags, nullptr, frames) !=
        noErr) {
        *frames = 0;
        return;
    }
    auto &s = *state(tap);
    if (*frames <= 0)
        return;
    // Check for signal even when the EQ is bypassed. A preroll can supply
    // silence. For unsupported PCM formats rely on successful delivery.
    bool signal = !s.enabled;
    for (unsigned j = 0; !signal && j < buffers->mNumberBuffers; ++j) {
        const auto &buf = buffers->mBuffers[j];
        auto *samples = static_cast<const float *>(buf.mData);
        if (!samples || buf.mDataByteSize < sizeof(float) * buf.mNumberChannels * size_t(*frames))
            continue;
        for (size_t i = 0; i < size_t(*frames) * buf.mNumberChannels; ++i) {
            if (std::abs(samples[i]) > 0.00001f) {
                signal = true;
                break;
            }
        }
    }
    if (signal)
        s.signalBuffers.fetch_add(1, std::memory_order_relaxed);
    if (!s.enabled)
        return;
    AMGain end{1, s.low.load(), s.mid.load(), s.high.load()};
    if (end.low == 1 && end.mid == 1 && end.high == 1 && s.last.low == 1 && s.last.mid == 1 &&
        s.last.high == 1)
        return;
    unsigned channel = 0;
    for (unsigned j = 0; j < buffers->mNumberBuffers; ++j) {
        auto &buf = buffers->mBuffers[j];
        auto *samples = static_cast<float *>(buf.mData);
        if (!samples || channel + buf.mNumberChannels > 8 ||
            buf.mDataByteSize < sizeof(float) * buf.mNumberChannels * size_t(*frames))
            return;
        for (CMItemCount i = 0; i < *frames; ++i) {
            float t = float(i + 1) / float(*frames);
            float low = s.last.low + t * (end.low - s.last.low);
            float mid = s.last.mid + t * (end.mid - s.last.mid);
            float high = s.last.high + t * (end.high - s.last.high);
            for (unsigned k = 0; k < buf.mNumberChannels; ++k) {
                auto &c = s.channels[channel + k];
                float x = *samples;
                c.bass += s.a * (x - c.bass);
                c.body += s.b * (x - c.body);
                *samples++ = low * c.bass + mid * (c.body - c.bass) + high * (x - c.body);
            }
        }
        channel += buf.mNumberChannels;
    }
    s.last = end;
    s.filtered.store(true, std::memory_order_relaxed);
}
} // namespace

MTAudioProcessingTapRef am_create_tap() {
    auto *filter = new (std::nothrow) Filter;
    if (!filter)
        return nullptr;
    MTAudioProcessingTapCallbacks cb{
        kMTAudioProcessingTapCallbacksVersion_0, filter, init, destroy, prepare, nullptr, process};
    MTAudioProcessingTapRef tap = nullptr;
    if (MTAudioProcessingTapCreate(kCFAllocatorDefault, &cb,
                                   kMTAudioProcessingTapCreationFlag_PreEffects, &tap) != noErr) {
        delete filter;
        return nullptr;
    }
    return tap;
}
int32_t am_filtered(MTAudioProcessingTapRef tap) {
    return state(tap)->filtered.load(std::memory_order_relaxed);
}
uint64_t am_signal_buffers(MTAudioProcessingTapRef tap) {
    return state(tap)->signalBuffers.load(std::memory_order_relaxed);
}
void am_eq(MTAudioProcessingTapRef tap, AMGain gain) {
    auto &s = *state(tap);
    s.low = gain.low;
    s.mid = gain.mid;
    s.high = gain.high;
}
#endif
