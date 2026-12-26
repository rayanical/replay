#include "SemanticCore.h"
#include "vendor/onnxruntime_c_api.h"
#include <dlfcn.h>
#include <math.h>

struct TFSemantic {
    void *library;
    const OrtApi *api;
    OrtEnv *env;
    OrtSession *session;
    OrtMemoryInfo *memory;
};

static int success(const OrtApi *api, OrtStatus *status) {
    if (!status) return 1;
    api->ReleaseStatus(status);
    return 0;
}

TFSemantic *TFSemanticOpen(const char *runtime, const char *model) {
    TFSemantic *ctx = calloc(1, sizeof(*ctx));
    if (!ctx) return NULL;
    ctx->library = dlopen(runtime, RTLD_LOCAL | RTLD_NOW);
    if (!ctx->library) goto fail;
    const OrtApiBase *(*getBase)(void) = dlsym(ctx->library, "OrtGetApiBase");
    if (!getBase) goto fail;
    ctx->api = getBase()->GetApi(ORT_API_VERSION);
    if (!ctx->api) goto fail;
    const OrtApi *api = ctx->api;
    if (!success(api, api->CreateEnv(ORT_LOGGING_LEVEL_ERROR, "Timefold", &ctx->env))) goto fail;
    if (!success(api, api->DisableTelemetryEvents(ctx->env))) goto fail;
    OrtSessionOptions *options = NULL;
    if (!success(api, api->CreateSessionOptions(&options))) goto fail;
    int ready = success(api, api->SetIntraOpNumThreads(options, 2)) &&
                success(api, api->SetInterOpNumThreads(options, 1)) &&
                success(api, api->AddSessionConfigEntry(options, "session.intra_op.allow_spinning", "0")) &&
                success(api, api->SetSessionGraphOptimizationLevel(options, ORT_ENABLE_ALL)) &&
                success(api, api->CreateSession(ctx->env, model, options, &ctx->session));
    api->ReleaseSessionOptions(options);
    if (!ready || !success(api, api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &ctx->memory))) goto fail;
    return ctx;
fail:
    TFSemanticClose(ctx);
    return NULL;
}

void TFSemanticClose(TFSemantic *ctx) {
    if (!ctx) return;
    if (ctx->memory) ctx->api->ReleaseMemoryInfo(ctx->memory);
    if (ctx->session) ctx->api->ReleaseSession(ctx->session);
    if (ctx->env) ctx->api->ReleaseEnv(ctx->env);
    if (ctx->library) dlclose(ctx->library);
    free(ctx);
}

int TFSemanticEncode(TFSemantic *ctx, int64_t *ids, size_t length, float *embedding) {
    if (length < 2 || length > 256) return 0;
    const OrtApi *api = ctx->api;
    int64_t mask[256], types[256] = {0};
    for (size_t i = 0; i < length; i++) mask[i] = 1;
    int64_t shape[2] = {1, (int64_t)length};
    int64_t *arrays[] = {ids, mask, types};
    const char *inputs[] = {"input_ids", "attention_mask", "token_type_ids"};
    const char *outputs[] = {"last_hidden_state"};
    OrtValue *tensors[3] = {NULL};
    OrtValue *output = NULL;
    OrtTensorTypeAndShapeInfo *info = NULL;
    int ready = 0;
    for (size_t i = 0; i < 3; i++) {
        if (!success(api, api->CreateTensorWithDataAsOrtValue(ctx->memory, arrays[i], length * sizeof(int64_t),
                     shape, 2, ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64, &tensors[i]))) goto done;
    }
    if (!success(api, api->Run(ctx->session, NULL, inputs, (const OrtValue *const *)tensors, 3, outputs, 1, &output))) goto done;
    if (!success(api, api->GetTensorTypeAndShape(output, &info))) goto done;
    size_t rank = 0;
    int64_t dimensions[3];
    ONNXTensorElementDataType type;
    if (!success(api, api->GetDimensionsCount(info, &rank)) || rank != 3 ||
        !success(api, api->GetDimensions(info, dimensions, 3)) ||
        dimensions[0] != 1 || dimensions[1] != (int64_t)length || dimensions[2] != 384 ||
        !success(api, api->GetTensorElementType(info, &type)) || type != ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT) goto done;
    void *data = NULL;
    if (!success(api, api->GetTensorMutableData(output, &data)) || !data) goto done;
    const float *tokens = data;
    float norm = 0;
    for (size_t j = 0; j < 384; j++) {
        float sum = 0;
        for (size_t i = 0; i < length; i++) sum += tokens[384 * i + j];
        embedding[j] = sum;
        norm += sum * sum;
    }
    if (!isfinite(norm) || norm <= 0) goto done;
    norm = sqrtf(norm);
    for (size_t j = 0; j < 384; j++) embedding[j] /= norm;
    ready = 1;
done:
    if (info) api->ReleaseTensorTypeAndShapeInfo(info);
    if (output) api->ReleaseValue(output);
    for (size_t i = 0; i < 3; i++) if (tensors[i]) api->ReleaseValue(tensors[i]);
    return ready;
}
