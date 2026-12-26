#ifndef TIMEFOLD_SEMANTIC_CORE_H
#define TIMEFOLD_SEMANTIC_CORE_H
#include <stdint.h>
#include <stddef.h>

typedef struct TFSemantic TFSemantic;
TFSemantic *TFSemanticOpen(const char *runtime, const char *model);
void TFSemanticClose(TFSemantic *context);
int TFSemanticEncode(TFSemantic *context, int64_t *ids, size_t length, float *embedding);

#endif
