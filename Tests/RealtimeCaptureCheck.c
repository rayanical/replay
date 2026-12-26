#include "RealtimeCore.h"
#include <AudioToolbox/AudioToolbox.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define REQUIRE(x) do { if (!(x)) { fprintf(stderr, "Failed at line %d: %s\n", __LINE__, #x); exit(1); } } while (0)
typedef struct { UInt32 count; AudioBuffer buffers[2]; } TwoBuffers;
static void deliver(TFRealtimeCapture *capture, float *mic, float *stereo, size_t frames, uint64_t host) {
    TwoBuffers list = {2, {{1, (UInt32)(frames * sizeof(float)), mic}, {2, (UInt32)(frames * 2 * sizeof(float)), stereo}}};
    AudioTimeStamp time = {0}; time.mFlags = kAudioTimeStampHostTimeValid; time.mHostTime = host;
    AudioBufferList output = {0};
    TFRealtimeCaptureIOProc(0, &time, (const AudioBufferList *)&list, &time, &output, &time, capture);
}

typedef struct { TFRealtimeCapture *capture; _Atomic int done; _Atomic int failed; } State;
static void *producer(void *arg) {
    State *s = arg;
    float mic[1024], stereo[2048];
    uint64_t host = mach_absolute_time();
    uint64_t step = AudioConvertNanosToHostTime((uint64_t)(1024.0 / 48000.0 * 1e9));
    for (size_t start = 0; start < 1048576; start += 1024) {
        for (size_t i = 0; i < 1024; i++) { mic[i] = (float)(start + i); stereo[i * 2] = mic[i] + 1; stereo[i * 2 + 1] = mic[i] + 2; }
        deliver(s->capture, mic, stereo, 1024, host); host += step;
        if (TFRealtimeCaptureErrors(s->capture)) { atomic_store(&s->failed, 1); break; }
    }
    atomic_store_explicit(&s->done, 1, memory_order_release);
    return NULL;
}
static void *consumer(void *arg) {
    State *s = arg; float mic[113], left[113], right[113]; size_t position = 0;
    for (;;) {
        size_t count = TFRealtimeCaptureRead(s->capture, mic, left, right, 113);
        for (size_t i = 0; i < count; i++, position++) {
            if (mic[i] != (float)position || left[i] != (float)position + 1 || right[i] != (float)position + 2) { atomic_store(&s->failed, 1); return NULL; }
        }
        if (!count && atomic_load_explicit(&s->done, memory_order_acquire)) break;
    }
    if (position != 1048576) atomic_store(&s->failed, 1);
    return NULL;
}
int main(void) {
    REQUIRE(!TFRealtimeCaptureCreate(3, 1, 1, 48000));
    TFRealtimeCapture *capture = TFRealtimeCaptureCreate(8, 1, 1, 48000);
    REQUIRE(capture); TFRealtimeCaptureSetActive(capture, 1);
    float mic[] = {0,1,2,3}, stereo[] = {10,20,11,21,12,22,13,23};
    uint64_t host = mach_absolute_time();
    deliver(capture, mic, stereo, 4, host);
    float a[8], b[8], c[8];
    REQUIRE(TFRealtimeCaptureRead(capture, a,b,c, 2) == 2);
    REQUIRE(a[0] == 0 && b[0] == 10 && c[0] == 20 && a[1] == 1 && b[1] == 11 && c[1] == 21);
    deliver(capture, mic, stereo, 4, host + AudioConvertNanosToHostTime(1000000));
    REQUIRE(TFRealtimeCaptureRead(capture, a,b,c, 8) == 6);
    REQUIRE(a[0] == 2 && a[1] == 3 && a[2] == 0 && a[5] == 3 && c[5] == 23);
    REQUIRE(TFRealtimeCaptureFirstHost(capture) == host && TFRealtimeCaptureLastActivity(capture) != 0);
    TFRealtimeCaptureDestroy(capture);

    capture = TFRealtimeCaptureCreate(8, 1, 1, 48000); REQUIRE(capture); TFRealtimeCaptureSetActive(capture, 1);
    deliver(capture, mic, stereo, 4, host);
    deliver(capture, mic, stereo, 4, host + AudioConvertNanosToHostTime(1000000));
    deliver(capture, mic, stereo, 4, host + AudioConvertNanosToHostTime(2000000));
    REQUIRE(TFRealtimeCaptureErrors(capture) & TF_CAPTURE_OVERFLOW);
    REQUIRE(TFRealtimeCaptureRead(capture,a,b,c,8) == 8);
    TFRealtimeCaptureDestroy(capture);

    capture = TFRealtimeCaptureCreate(8, 1, 2, 48000); REQUIRE(capture); TFRealtimeCaptureSetActive(capture, 1);
    typedef struct { UInt32 count; AudioBuffer buffers[3]; } ThreeBuffers;
    float multiMic[] = {1, 99, 2, 99}, left[] = {3, 4}, right[] = {5, 6};
    ThreeBuffers split = {3, {{2, sizeof(multiMic), multiMic}, {1, sizeof(left), left}, {1, sizeof(right), right}}};
    AudioTimeStamp timestamp = {0}; timestamp.mFlags = kAudioTimeStampHostTimeValid; timestamp.mHostTime = host;
    AudioBufferList emptyOutput = {0};
    TFRealtimeCaptureIOProc(0, &timestamp, (AudioBufferList *)&split, &timestamp, &emptyOutput, &timestamp, capture);
    REQUIRE(TFRealtimeCaptureRead(capture,a,b,c,8) == 2);
    REQUIRE(a[0] == 1 && a[1] == 2 && b[0] == 3 && b[1] == 4 && c[0] == 5 && c[1] == 6);
    split.buffers[2].mDataByteSize -= sizeof(float);
    TFRealtimeCaptureIOProc(0, &timestamp, (AudioBufferList *)&split, &timestamp, &emptyOutput, &timestamp, capture);
    REQUIRE(TFRealtimeCaptureErrors(capture) & TF_CAPTURE_LAYOUT);
    TFRealtimeCaptureDestroy(capture);

    capture = TFRealtimeCaptureCreate(8, 1, 1, 48000); REQUIRE(capture); TFRealtimeCaptureSetActive(capture, 1);
    deliver(capture, mic, stereo, 4, 0);
    REQUIRE(TFRealtimeCaptureErrors(capture) & TF_CAPTURE_TIMING);
    TFRealtimeCaptureDestroy(capture);

    capture = TFRealtimeCaptureCreate(8, 1, 1, 48000); REQUIRE(capture); TFRealtimeCaptureSetActive(capture, 1);
    deliver(capture, mic, stereo, 4, host);
    deliver(capture, mic, stereo, 4, host + AudioConvertNanosToHostTime(2000000000));
    REQUIRE(TFRealtimeCaptureErrors(capture) & TF_CAPTURE_TIMING);
    REQUIRE(TFRealtimeCaptureRead(capture, a,b,c,8) == 4);
    TFRealtimeCaptureDestroy(capture);

    State state = {TFRealtimeCaptureCreate(1048576, 1, 1, 48000), 0, 0}; REQUIRE(state.capture);
    TFRealtimeCaptureSetActive(state.capture, 1);
    pthread_t p, q; REQUIRE(!pthread_create(&p,NULL,producer,&state)); REQUIRE(!pthread_create(&q,NULL,consumer,&state));
    pthread_join(p,NULL); pthread_join(q,NULL);
    REQUIRE(!atomic_load(&state.failed)); REQUIRE(!TFRealtimeCaptureErrors(state.capture));
    TFRealtimeCaptureDestroy(state.capture);
    puts("C real-time callback: layout, wrap, overflow, invalid timing, and 1,048,576-frame concurrent transfer passed");
}
