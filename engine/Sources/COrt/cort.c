#include "include/COrt.h"
#include "onnxruntime_c_api.h"
#include <dlfcn.h>
#include <pthread.h>
#include <stdio.h>

#define MAX_IO 8
struct COrtSession { OrtSession *session; char *in[MAX_IO]; char *out[MAX_IO]; size_t in_count, out_count; };

static const OrtApi *api;
static OrtEnv *env;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;

static int failed(OrtStatus *st, char *error, size_t n) {
  if (!st) return 0;
  snprintf(error, n, "%s", api->GetErrorMessage(st));
  api->ReleaseStatus(st);
  return 1;
}

static int load(const char *library, char *error, size_t n) {
  if (env) return 1;
  // Microsoft's builds report usage over the network by default. This has to be set before the library loads:
  // DisableTelemetryEvents alone comes after a first event has already been sent.
  setenv("ORT_DISABLE_TELEMETRY", "1", 1);
  void *h = dlopen(library, RTLD_NOW | RTLD_LOCAL);
  if (!h) { snprintf(error, n, "%s", dlerror()); return 0; }
  const OrtApiBase *(*base)(void) = (const OrtApiBase *(*)(void))dlsym(h, "OrtGetApiBase");
  api = base ? base()->GetApi(ORT_API_VERSION) : NULL;
  if (!api) { snprintf(error, n, "This ONNX Runtime is too old."); return 0; }
  if (failed(api->CreateEnv(ORT_LOGGING_LEVEL_ERROR, "axon", &env), error, n)) { env = NULL; return 0; }
  return !failed(api->DisableTelemetryEvents(env), error, n);
}

COrtSession *cort_open(const char *library, const char *model, char *error, size_t n) {
  pthread_mutex_lock(&lock);
  int ok = load(library, error, n);
  pthread_mutex_unlock(&lock);
  if (!ok) return NULL;
  COrtSession *s = calloc(1, sizeof *s);
  OrtSessionOptions *o = NULL;
  OrtAllocator *a = NULL;
  if (failed(api->CreateSessionOptions(&o), error, n)) { free(s); return NULL; }
  int bad = failed(api->SetIntraOpNumThreads(o, 1), error, n) || failed(api->SetInterOpNumThreads(o, 1), error, n) ||
            failed(api->CreateSession(env, model, o, &s->session), error, n) || failed(api->GetAllocatorWithDefaultOptions(&a), error, n) ||
            failed(api->SessionGetInputCount(s->session, &s->in_count), error, n) || failed(api->SessionGetOutputCount(s->session, &s->out_count), error, n);
  api->ReleaseSessionOptions(o);
  if (!bad && (s->in_count > MAX_IO || s->out_count > MAX_IO)) { snprintf(error, n, "The model has too many inputs or outputs."); bad = 1; s->in_count = s->out_count = 0; }
  for (size_t i = 0; !bad && i < s->in_count; i++) bad = failed(api->SessionGetInputName(s->session, i, a, &s->in[i]), error, n);
  for (size_t i = 0; !bad && i < s->out_count; i++) bad = failed(api->SessionGetOutputName(s->session, i, a, &s->out[i]), error, n);
  if (bad) { cort_close(s); return NULL; }
  return s;
}

int cort_run(COrtSession *s, const COrtInput *in, size_t in_count, float *const *outputs, const size_t *capacities, size_t *counts, size_t out_count, char *error, size_t n) {
  OrtMemoryInfo *mem = NULL;
  OrtValue *iv[MAX_IO] = {0}, *ov[MAX_IO] = {0};
  const char *names[MAX_IO];
  if (in_count > MAX_IO || out_count > s->out_count) { snprintf(error, n, "Bad input or output count."); return 0; }
  int bad = failed(api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &mem), error, n);
  for (size_t i = 0; !bad && i < in_count; i++) {
    size_t count = 1;
    for (size_t d = 0; d < in[i].rank; d++) count *= (size_t)in[i].shape[d];
    names[i] = in[i].name;
    bad = failed(api->CreateTensorWithDataAsOrtValue(mem, (void *)in[i].data, count * (in[i].is_int64 ? 8 : 4), in[i].shape, in[i].rank,
                 in[i].is_int64 ? ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64 : ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &iv[i]), error, n);
  }
  bad = bad || failed(api->Run(s->session, NULL, names, (const OrtValue *const *)iv, in_count, (const char *const *)s->out, out_count, ov), error, n);
  for (size_t i = 0; !bad && i < out_count; i++) {
    OrtTensorTypeAndShapeInfo *info = NULL;
    float *data = NULL;
    bad = failed(api->GetTensorTypeAndShape(ov[i], &info), error, n) || failed(api->GetTensorShapeElementCount(info, &counts[i]), error, n) ||
          failed(api->GetTensorMutableData(ov[i], (void **)&data), error, n);
    if (info) api->ReleaseTensorTypeAndShapeInfo(info);
    if (!bad && counts[i] > capacities[i]) { snprintf(error, n, "Output %zu is larger than expected.", i); bad = 1; }
    if (!bad) memcpy(outputs[i], data, counts[i] * sizeof(float));
  }
  for (size_t i = 0; i < MAX_IO; i++) { if (iv[i]) api->ReleaseValue(iv[i]); if (ov[i]) api->ReleaseValue(ov[i]); }
  if (mem) api->ReleaseMemoryInfo(mem);
  return !bad;
}

const char *cort_input_name(COrtSession *s, size_t i) { return i < s->in_count ? s->in[i] : NULL; }
const char *cort_output_name(COrtSession *s, size_t i) { return i < s->out_count ? s->out[i] : NULL; }
void cort_close(COrtSession *s) {
  OrtAllocator *a = NULL;
  OrtStatus *st = api->GetAllocatorWithDefaultOptions(&a);
  if (st) api->ReleaseStatus(st);
  for (size_t i = 0; a && i < MAX_IO; i++) {
    if (s->in[i] && (st = api->AllocatorFree(a, s->in[i]))) api->ReleaseStatus(st);
    if (s->out[i] && (st = api->AllocatorFree(a, s->out[i]))) api->ReleaseStatus(st);
  }
  if (s->session) api->ReleaseSession(s->session);
  free(s);
}
