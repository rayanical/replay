#ifndef TIMEFOLD_REALTIME_CORE_H
#define TIMEFOLD_REALTIME_CORE_H
#include <CoreAudio/CoreAudio.h>
#include <stddef.h>
#include <stdint.h>

typedef struct TFRealtimeCapture TFRealtimeCapture;
enum { TF_CAPTURE_OVERFLOW = 1, TF_CAPTURE_LAYOUT = 2, TF_CAPTURE_TIMING = 4 };

// These functions are called outside the real-time callback unless noted.
TFRealtimeCapture * _Nullable TFRealtimeCaptureCreate(size_t capacity, size_t micBuffers, size_t tapBuffers, double sampleRate);
void TFRealtimeCaptureDestroy(TFRealtimeCapture * _Nonnull capture);
void TFRealtimeCaptureSetActive(TFRealtimeCapture * _Nonnull capture, int active);
uint32_t TFRealtimeCaptureErrors(const TFRealtimeCapture * _Nonnull capture);
uint64_t TFRealtimeCaptureFirstHost(const TFRealtimeCapture * _Nonnull capture);
uint64_t TFRealtimeCaptureLastActivity(const TFRealtimeCapture * _Nonnull capture);
size_t TFRealtimeCaptureAvailableFrames(const TFRealtimeCapture * _Nonnull capture);
size_t TFRealtimeCaptureRead(TFRealtimeCapture * _Nonnull capture, float * _Nonnull mic, float * _Nonnull left, float * _Nonnull right, size_t maximum);

// Registered directly with Core Audio. Performs no allocation, locks, or Swift calls.
OSStatus TFRealtimeCaptureIOProc(AudioObjectID device, const AudioTimeStamp * _Nonnull now,
    const AudioBufferList * _Nonnull input, const AudioTimeStamp * _Nonnull inputTime,
    AudioBufferList * _Nonnull output, const AudioTimeStamp * _Nonnull outputTime, void * _Nullable clientData);
#endif
