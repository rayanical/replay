#include "TimefoldFLAC.h"
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static void check(unsigned frames, int pattern) {
    int16_t *input = malloc((size_t)frames * 3 * sizeof(*input)); assert(input);
    uint32_t x = 0x914da33u;
    for (size_t i = 0; i < (size_t)frames * 3; i++) {
        x = x * 1664525u + 1013904223u;
        input[i] = pattern == 0 ? 0 : pattern == 1 ? (int16_t)(x >> 16) : (i % 2 ? INT16_MIN : INT16_MAX);
    }
    uint8_t *encoded = NULL; size_t length = 0;
    assert(TFFLACEncode(input, frames, &encoded, &length) == 0 && length > 0);
    int16_t *decoded = NULL; uint32_t decodedFrames = 0;
    assert(TFFLACDecode(encoded, length, frames, &decoded, &decodedFrames) == 0);
    assert(decodedFrames == frames && memcmp(input, decoded, (size_t)frames * 3 * sizeof(*input)) == 0);
    TFFLACFree(decoded);
    assert(TFFLACDecode(encoded, length, frames - 1, &decoded, &decodedFrames) != 0);
    TFFLACFree(encoded); free(input);
}
int main(void) {
    check(2, 0); check(1024, 1); check(240000, 2); check(240000, 1);
    puts("libFLAC lossless 3-channel round trip and decoder bounds passed");
    return 0;
}
