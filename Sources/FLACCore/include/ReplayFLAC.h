#ifndef REPLAY_FLAC_H
#define REPLAY_FLAC_H
#include <stddef.h>
#include <stdint.h>
// Each call owns its returned allocation; release it with ReplayFLACFree.
int ReplayFLACEncode(const int16_t *samples, uint32_t frames, uint8_t **output, size_t *output_size);
int ReplayFLACDecode(const uint8_t *input, size_t input_size, uint32_t max_frames, int16_t **output, uint32_t *output_frames);
void ReplayFLACFree(void *p);
void ReplayPCMDeinterleave(const void *input, float *left, float *right, float *mic, uint32_t frames);
void ReplayPCMInterleave(const float *left, const float *right, const float *mic, int16_t *output, uint32_t frames);
#endif
