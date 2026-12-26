#include "RealtimeCore.h"
#include <mach/mach_time.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <limits.h>

struct TFRealtimeCapture {
    float *samples;
    size_t capacity;
    size_t mask;
    size_t micBuffers;
    size_t tapBuffers;
    double ticksPerFrame;
    uint64_t timingTolerance;
    _Atomic uint64_t written;
    _Atomic uint64_t read;
    _Atomic uint64_t firstHost;
    _Atomic uint64_t lastActivity;
    _Atomic uint32_t errors;
    _Atomic int active;
    // Core Audio invokes this IOProc serially for a device.
    uint64_t previousHost;
    size_t previousFrames;
};

TFRealtimeCapture *TFRealtimeCaptureCreate(size_t capacity, size_t micBuffers, size_t tapBuffers, double sampleRate) {
    if (!capacity || (capacity & (capacity - 1)) || capacity > SIZE_MAX / (3 * sizeof(float)) ||
        !micBuffers || (tapBuffers != 1 && tapBuffers != 2) || !(sampleRate >= 8000 && sampleRate <= 192000)) return NULL;
    TFRealtimeCapture *p = calloc(1, sizeof(*p));
    if (!p) return NULL;
    p->samples = calloc(capacity * 3, sizeof(float));
    if (!p->samples) { free(p); return NULL; }
    mach_timebase_info_data_t timebase;
    if (mach_timebase_info(&timebase) != KERN_SUCCESS || !timebase.numer || !timebase.denom) { free(p->samples); free(p); return NULL; }
    double ticksPerSecond = 1000000000.0 * (double)timebase.denom / (double)timebase.numer;
    // Fault in the sample pages before starting a real-time IOProc.
    volatile float *pages = p->samples;
    for (size_t i = 0; i < capacity * 3; i += 1024) pages[i] = 0.0f;
    p->capacity = capacity; p->mask = capacity - 1;
    p->micBuffers = micBuffers; p->tapBuffers = tapBuffers;
    p->ticksPerFrame = ticksPerSecond / sampleRate;
    p->timingTolerance = (uint64_t)(ticksPerSecond * 0.05);
    atomic_init(&p->written, 0); atomic_init(&p->read, 0); atomic_init(&p->firstHost, 0);
    atomic_init(&p->lastActivity, 0); atomic_init(&p->errors, 0); atomic_init(&p->active, 0);
    if (!atomic_is_lock_free(&p->written) || !atomic_is_lock_free(&p->read) ||
        !atomic_is_lock_free(&p->firstHost) || !atomic_is_lock_free(&p->lastActivity) ||
        !atomic_is_lock_free(&p->errors) || !atomic_is_lock_free(&p->active)) {
        free(p->samples); free(p); return NULL;
    }
    return p;
}
void TFRealtimeCaptureDestroy(TFRealtimeCapture *p) { if (p) { free(p->samples); free(p); } }
void TFRealtimeCaptureSetActive(TFRealtimeCapture *p, int value) { atomic_store_explicit(&p->active, value != 0, memory_order_release); }
uint32_t TFRealtimeCaptureErrors(const TFRealtimeCapture *p) { return atomic_load_explicit(&p->errors, memory_order_acquire); }
uint64_t TFRealtimeCaptureFirstHost(const TFRealtimeCapture *p) { return atomic_load_explicit(&p->firstHost, memory_order_acquire); }
uint64_t TFRealtimeCaptureLastActivity(const TFRealtimeCapture *p) { return atomic_load_explicit(&p->lastActivity, memory_order_relaxed); }
size_t TFRealtimeCaptureAvailableFrames(const TFRealtimeCapture *p) {
    uint64_t head = atomic_load_explicit(&p->read, memory_order_relaxed);
    uint64_t tail = atomic_load_explicit(&p->written, memory_order_acquire);
    uint64_t available = tail - head;
    return available > p->capacity ? p->capacity : (size_t)available;
}
size_t TFRealtimeCaptureRead(TFRealtimeCapture *p, float *mic, float *left, float *right, size_t maximum) {
    if (!p || !mic || !left || !right || !maximum) return 0;
    uint64_t head = atomic_load_explicit(&p->read, memory_order_relaxed);
    uint64_t tail = atomic_load_explicit(&p->written, memory_order_acquire);
    size_t available = (size_t)(tail - head);
    size_t count = available < maximum ? available : maximum;
    for (size_t i = 0; i < count; i++) {
        size_t at = ((size_t)(head + i) & p->mask) * 3;
        mic[i] = p->samples[at]; left[i] = p->samples[at + 1]; right[i] = p->samples[at + 2];
    }
    atomic_store_explicit(&p->read, head + count, memory_order_release);
    return count;
}
OSStatus TFRealtimeCaptureIOProc(AudioObjectID device, const AudioTimeStamp *now,
    const AudioBufferList *input, const AudioTimeStamp *inputTime,
    AudioBufferList *output, const AudioTimeStamp *outputTime, void *clientData) {
    (void)device; (void)now; (void)output; (void)outputTime;
    TFRealtimeCapture *p = clientData;
    if (!p || !atomic_load_explicit(&p->active, memory_order_acquire)) return noErr;
    if (!input || input->mNumberBuffers != p->micBuffers + p->tapBuffers || !inputTime) goto layout_error;
    const AudioBuffer *m = &input->mBuffers[0], *s = &input->mBuffers[p->micBuffers];
    if (!m->mData || !s->mData || !m->mNumberChannels) goto layout_error;
    size_t stride = m->mNumberChannels;
    if (m->mDataByteSize % (sizeof(float) * stride)) goto layout_error;
    size_t count = m->mDataByteSize / (sizeof(float) * stride);
    if (!count) return noErr;
    const float *microphone = m->mData, *left = s->mData, *right;
    size_t systemStride;
    if (p->tapBuffers == 1 && s->mNumberChannels == 2 && s->mDataByteSize == count * 2 * sizeof(float)) {
        right = left + 1; systemStride = 2;
    } else if (p->tapBuffers == 2 && s->mNumberChannels == 1 && s->mDataByteSize == count * sizeof(float)) {
        const AudioBuffer *r = &input->mBuffers[p->micBuffers + 1];
        if (!r->mData || r->mNumberChannels != 1 || r->mDataByteSize != count * sizeof(float)) goto layout_error;
        right = r->mData; systemStride = 1;
    } else goto layout_error;
    if (!(inputTime->mFlags & kAudioTimeStampHostTimeValid) || !inputTime->mHostTime) goto timing_error;
    uint64_t host = inputTime->mHostTime;
    if (p->previousHost) {
        if (host <= p->previousHost) goto timing_error;
        uint64_t delta = host - p->previousHost;
        uint64_t expected = (uint64_t)(p->previousFrames * p->ticksPerFrame);
        uint64_t difference = delta > expected ? delta - expected : expected - delta;
        uint64_t tolerance = expected > UINT64_MAX / 4 ? UINT64_MAX : expected * 4;
        if (tolerance < p->timingTolerance) tolerance = p->timingTolerance;
        if (difference > tolerance) goto timing_error;
    }
    uint64_t tail = atomic_load_explicit(&p->written, memory_order_relaxed);
    uint64_t head = atomic_load_explicit(&p->read, memory_order_acquire);
    if (count > p->capacity || tail - head > p->capacity || count > p->capacity - (size_t)(tail - head)) {
        atomic_fetch_or_explicit(&p->errors, TF_CAPTURE_OVERFLOW, memory_order_release); return noErr;
    }
    for (size_t i = 0; i < count; i++) {
        size_t at = ((size_t)(tail + i) & p->mask) * 3;
        p->samples[at] = microphone[i * stride];
        p->samples[at + 1] = left[i * systemStride];
        p->samples[at + 2] = right[i * systemStride];
    }
    atomic_store_explicit(&p->written, tail + count, memory_order_release);
    if (!atomic_load_explicit(&p->firstHost, memory_order_relaxed)) atomic_store_explicit(&p->firstHost, host, memory_order_release);
    p->previousHost = host; p->previousFrames = count;
    atomic_store_explicit(&p->lastActivity, mach_absolute_time(), memory_order_relaxed);
    return noErr;
layout_error:
    atomic_fetch_or_explicit(&p->errors, TF_CAPTURE_LAYOUT, memory_order_release); return noErr;
timing_error:
    atomic_fetch_or_explicit(&p->errors, TF_CAPTURE_TIMING, memory_order_release); return noErr;
}
