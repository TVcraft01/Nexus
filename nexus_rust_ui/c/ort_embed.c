// Small C shim around the ONNX Runtime C API already installed with Piper.
// It loads libonnxruntime with dlopen at first use, runs the bundled TitaNet
// speaker model on a float waveform, and writes the 192-d embedding. No new
// library is linked or downloaded.

#include "onnxruntime_c_api.h"
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const OrtApi *g_api = NULL;
static OrtEnv *g_env = NULL;
static OrtSession *g_session = NULL;
static OrtMemoryInfo *g_mem = NULL;
static const unsigned char *g_model_ptr = NULL;
static size_t g_model_len = 0;

static int get_api(void) {
    if (g_api) return 0;
    const char *env_lib = getenv("NEXUS_ORT_LIB");
    char home_path[1024];
    const char *home = getenv("HOME");
    if (home && *home) {
        snprintf(home_path, sizeof(home_path),
                 "%s/.local/opt/piper/libonnxruntime.so.1.14.1", home);
    } else {
        home_path[0] = '\0';
    }
    const char *candidates[4] = {
        env_lib && *env_lib ? env_lib : NULL,
        home_path[0] ? home_path : NULL,
        "libonnxruntime.so.1.14.1",
        "libonnxruntime.so",
    };
    void *lib = NULL;
    for (int i = 0; i < 4 && !lib; i++) {
        if (candidates[i]) lib = dlopen(candidates[i], RTLD_NOW | RTLD_LOCAL);
    }
    if (!lib) {
        fprintf(stderr, "NEXUS proactive: onnxruntime not found: %s\n", dlerror());
        return 1;
    }
    const OrtApiBase *(*get_base)(void) =
        (const OrtApiBase *(*)(void))dlsym(lib, "OrtGetApiBase");
    if (!get_base) {
        fprintf(stderr, "NEXUS proactive: OrtGetApiBase missing\n");
        return 2;
    }
    const OrtApiBase *base = get_base();
    const OrtApi *api = base->GetApi(1);
    if (!api) {
        fprintf(stderr, "NEXUS proactive: OrtApi version 1 missing\n");
        return 3;
    }
    g_api = api;
    return 0;
}

int nexus_ort_embed(const unsigned char *model, size_t model_len,
                    const float *wave, size_t samples, float *out) {
    if (get_api() != 0) return 10;
    const OrtApi *api = g_api;
    OrtStatus *st = NULL;
    if (!g_env) {
        st = api->CreateEnv(ORT_LOGGING_LEVEL_ERROR, "nexus-proactive", &g_env);
        if (st) {
            fprintf(stderr, "NEXUS proactive: CreateEnv: %s\n", api->GetErrorMessage(st));
            return 11;
        }
    }
    if (!g_session || g_model_ptr != model || g_model_len != model_len) {
        OrtSessionOptions *opts = NULL;
        st = api->CreateSessionOptions(&opts);
        if (st) {
            fprintf(stderr, "NEXUS proactive: CreateSessionOptions: %s\n",
                    api->GetErrorMessage(st));
            return 12;
        }
        OrtSession *session = NULL;
        st = api->CreateSessionFromArray(g_env, model, model_len, opts, &session);
        api->ReleaseSessionOptions(opts);
        if (st) {
            fprintf(stderr, "NEXUS proactive: CreateSession: %s\n",
                    api->GetErrorMessage(st));
            return 13;
        }
        if (g_session) api->ReleaseSession(g_session);
        g_session = session;
        g_model_ptr = model;
        g_model_len = model_len;
    }
    if (!g_mem) {
        st = api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &g_mem);
        if (st) {
            fprintf(stderr, "NEXUS proactive: CreateCpuMemoryInfo: %s\n",
                    api->GetErrorMessage(st));
            return 14;
        }
    }
    int64_t dims[2] = {1, (int64_t)samples};
    OrtValue *input = NULL;
    st = api->CreateTensorWithDataAsOrtValue(
        g_mem, (void *)wave, samples * sizeof(float), dims, 2,
        ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &input);
    if (st) {
        fprintf(stderr, "NEXUS proactive: CreateTensor: %s\n", api->GetErrorMessage(st));
        return 15;
    }
    const char *in_names[] = {"waveform"};
    const char *out_names[] = {"embedding"};
    OrtValue *output = NULL;
    st = api->Run(g_session, NULL, in_names, (const OrtValue *const *)&input, 1,
                  out_names, 1, &output);
    api->ReleaseValue(input);
    if (st) {
        fprintf(stderr, "NEXUS proactive: Run: %s\n", api->GetErrorMessage(st));
        return 16;
    }
    float *data = NULL;
    st = api->GetTensorMutableData(output, (void **)&data);
    if (st || !data) {
        if (st) {
            fprintf(stderr, "NEXUS proactive: GetTensor: %s\n", api->GetErrorMessage(st));
        }
        api->ReleaseValue(output);
        return 17;
    }
    memcpy(out, data, 192 * sizeof(float));
    api->ReleaseValue(output);
    return 0;
}
