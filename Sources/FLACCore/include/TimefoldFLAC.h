#ifndef TIMEFOLD_FLAC_H
#define TIMEFOLD_FLAC_H
#include <stddef.h>
#include <stdint.h>
// Each call owns its returned allocation; release it with TFFLACFree.
int TFFLACEncode(const int16_t *samples, uint32_t frames, uint8_t **output, size_t *output_size);
int TFFLACDecode(const uint8_t *input, size_t input_size, uint32_t max_frames, int16_t **output, uint32_t *output_frames);
void TFFLACFree(void *p);
void TFPCMDeinterleave(const void *input, float *left, float *right, float *mic, uint32_t frames);
void TFPCMInterleave(const float *left, const float *right, const float *mic, int16_t *output, uint32_t frames);
#endif
