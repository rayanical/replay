#include "ReplayFLAC.h"
#include "FLAC/stream_encoder.h"
#include "FLAC/stream_decoder.h"
#include "share/private.h"
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <limits.h>
#include <math.h>

// Private in-memory blocks are either a silence tag and frame count, or a FLAC
// stream containing L/R/mic or one shared L/R channel followed by the mic.
static const uint8_t silenceTag[4] = {'R','P','Z','0'};
typedef struct { uint8_t *data; size_t length, capacity; int failed; } Output;
static FLAC__StreamEncoderWriteStatus write_encoded(const FLAC__StreamEncoder *encoder, const FLAC__byte buffer[], size_t bytes, uint32_t samples, uint32_t frame, void *opaque) {
    (void)encoder; (void)samples; (void)frame;
    Output *out = opaque;
    if (bytes > SIZE_MAX - out->length) { out->failed = 1; return FLAC__STREAM_ENCODER_WRITE_STATUS_FATAL_ERROR; }
    size_t required = out->length + bytes;
    if (required > out->capacity) {
        size_t capacity = out->capacity ? out->capacity : 4096;
        while (capacity < required) { if (capacity > SIZE_MAX / 2) { out->failed = 1; return FLAC__STREAM_ENCODER_WRITE_STATUS_FATAL_ERROR; } capacity *= 2; }
        uint8_t *next = realloc(out->data, capacity);
        if (!next) { out->failed = 1; return FLAC__STREAM_ENCODER_WRITE_STATUS_FATAL_ERROR; }
        out->data = next; out->capacity = capacity;
    }
    memcpy(out->data + out->length, buffer, bytes); out->length += bytes;
    return FLAC__STREAM_ENCODER_WRITE_STATUS_OK;
}
int ReplayFLACEncode(const int16_t *samples, uint32_t frames, uint8_t **output, size_t *output_size) {
    if (!samples || !output || !output_size || !frames || frames > 240000) return -1;
    *output = NULL; *output_size = 0;
    int same = 1, silent = 1;
    for (uint32_t i = 0; i < frames; i++) {
        same &= samples[(size_t)i * 3] == samples[(size_t)i * 3 + 1];
        silent &= (samples[(size_t)i * 3] | samples[(size_t)i * 3 + 1] | samples[(size_t)i * 3 + 2]) == 0;
    }
    if (silent) {
        uint8_t *marker = malloc(sizeof(silenceTag) + sizeof(frames));
        if (!marker) return -1;
        memcpy(marker, silenceTag, sizeof(silenceTag));
        memcpy(marker + sizeof(silenceTag), &frames, sizeof(frames));
        *output = marker;
        *output_size = sizeof(silenceTag) + sizeof(frames);
        return 0;
    }
    FLAC__StreamEncoder *enc = FLAC__stream_encoder_new(); if (!enc) return -1;
    Output result = {0}; int status = -1;
    unsigned channels = same ? 2 : 3;
    // Our non-seekable writer cannot backfill the final STREAMINFO digest.
    if (!FLAC__stream_encoder_set_channels(enc, channels) || !FLAC__stream_encoder_set_bits_per_sample(enc, 16) ||
        !FLAC__stream_encoder_set_sample_rate(enc, 48000) || !FLAC__stream_encoder_set_compression_level(enc, 3) ||
        !FLAC__stream_encoder_set_do_md5(enc, 0) ||
        !FLAC__stream_encoder_set_total_samples_estimate(enc, frames)) goto done;
    if (FLAC__stream_encoder_init_stream(enc, write_encoded, NULL, NULL, NULL, &result) != FLAC__STREAM_ENCODER_INIT_STATUS_OK) goto done;
    FLAC__int32 *buffer = malloc((size_t)frames * channels * sizeof(*buffer)); if (!buffer) goto finish;
    if (same) {
        for (uint32_t i = 0; i < frames; i++) {
            buffer[2*i] = samples[3*i];
            buffer[2*i+1] = samples[3*i+2];
        }
    } else {
        for (size_t i = 0; i < (size_t)frames * 3; i++) buffer[i] = samples[i];
    }
    int ok = FLAC__stream_encoder_process_interleaved(enc, buffer, frames); free(buffer);
    if (!ok) goto finish;
    if (!FLAC__stream_encoder_finish(enc) || result.failed) goto done;
    uint8_t *trimmed = realloc(result.data, result.length);
    *output = trimmed ? trimmed : result.data; *output_size = result.length; result.data = NULL; status = 0; goto done;
finish:
    (void)FLAC__stream_encoder_finish(enc);
done:
    FLAC__stream_encoder_delete(enc); free(result.data); return status;
}
typedef struct { const uint8_t *data; size_t size, offset; int16_t *samples; uint32_t frames, capacity; int failed; } Input;
static FLAC__StreamDecoderReadStatus read_encoded(const FLAC__StreamDecoder *decoder, FLAC__byte buffer[], size_t *bytes, void *opaque) {
    (void)decoder; Input *in = opaque;
    if (!*bytes) return FLAC__STREAM_DECODER_READ_STATUS_ABORT;
    size_t left = in->size - in->offset; if (!left) { *bytes = 0; return FLAC__STREAM_DECODER_READ_STATUS_END_OF_STREAM; }
    if (*bytes > left) *bytes = left; memcpy(buffer, in->data + in->offset, *bytes); in->offset += *bytes;
    return FLAC__STREAM_DECODER_READ_STATUS_CONTINUE;
}
static FLAC__StreamDecoderWriteStatus write_decoded(const FLAC__StreamDecoder *decoder, const FLAC__Frame *frame, const FLAC__int32 * const channels[], void *opaque) {
    (void)decoder; Input *in = opaque; uint32_t count = frame->header.blocksize;
    if ((frame->header.channels < 2 || frame->header.channels > 3) || frame->header.bits_per_sample != 16 || frame->header.sample_rate != 48000 || count > in->capacity - in->frames) { in->failed = 1; return FLAC__STREAM_DECODER_WRITE_STATUS_ABORT; }
    for (uint32_t i = 0; i < count; i++) for (int c = 0; c < 3; c++) {
        unsigned source = frame->header.channels == 2 ? (c == 2) : c;
        if (channels[source][i] < INT16_MIN || channels[source][i] > INT16_MAX) { in->failed = 1; return FLAC__STREAM_DECODER_WRITE_STATUS_ABORT; }
        in->samples[((size_t)in->frames + i) * 3 + c] = (int16_t)channels[source][i];
    }
    in->frames += count; return FLAC__STREAM_DECODER_WRITE_STATUS_CONTINUE;
}
static void decoder_error(const FLAC__StreamDecoder *decoder, FLAC__StreamDecoderErrorStatus status, void *opaque) { (void)decoder; (void)status; ((Input *)opaque)->failed = 1; }
int ReplayFLACDecode(const uint8_t *input, size_t input_size, uint32_t max_frames, int16_t **output, uint32_t *output_frames) {
    if (!input || !input_size || !output || !output_frames || !max_frames || max_frames > 240000) return -1;
    *output = NULL; *output_frames = 0; Input in = {.data=input,.size=input_size,.capacity=max_frames};
    if (input_size == sizeof(silenceTag) + sizeof(uint32_t) && !memcmp(input, silenceTag, sizeof(silenceTag))) {
        uint32_t frames;
        memcpy(&frames, input + sizeof(silenceTag), sizeof(frames));
        if (!frames || frames > max_frames) return -1;
        *output = calloc((size_t)frames * 3, sizeof(int16_t));
        if (!*output) return -1;
        *output_frames = frames;
        return 0;
    }
    in.samples = malloc((size_t)max_frames * 3 * sizeof(*in.samples)); if (!in.samples) return -1;
    FLAC__StreamDecoder *dec = FLAC__stream_decoder_new(); if (!dec) { free(in.samples); return -1; }
    int status = -1;
    if (FLAC__stream_decoder_init_stream(dec, read_encoded, NULL, NULL, NULL, NULL, write_decoded, NULL, decoder_error, &in) != FLAC__STREAM_DECODER_INIT_STATUS_OK) goto done;
    if (!FLAC__stream_decoder_process_until_end_of_stream(dec) || in.failed) goto done;
    if (!FLAC__stream_decoder_finish(dec)) goto done;
    *output = in.samples; *output_frames = in.frames; in.samples = NULL; status = 0;
done:
    FLAC__stream_decoder_delete(dec); free(in.samples); return status;
}
void ReplayFLACFree(void *p) { free(p); }

void ReplayPCMInterleave(const float *left, const float *right, const float *mic, int16_t *output, uint32_t frames) {
    for (uint32_t i = 0; i < frames; i++) {
        float values[3] = {left[i], right[i], mic[i]};
        for (unsigned channel = 0; channel < 3; channel++) {
            float value = values[channel];
            if (!isfinite(value)) value = 0;
            value = fmaxf(-1.0f, fminf(32767.0f / 32768.0f, value));
            output[(size_t)i * 3 + channel] = (int16_t)lrintf(value * 32768.0f);
        }
    }
}

void ReplayPCMDeinterleave(const void *input, float *left, float *right, float *mic, uint32_t frames) {
    const uint8_t *bytes = input;
    for (uint32_t i = 0; i < frames; i++) {
        int16_t values[3]; memcpy(values, bytes + (size_t)i * 6, sizeof(values));
        left[i] = values[0] / 32768.0f; right[i] = values[1] / 32768.0f; mic[i] = values[2] / 32768.0f;
    }
}
