// A minimal wrapper around the ONNX Runtime C API, which is a table of several hundred function pointers.
#pragma once
#include <stddef.h>
#include <stdint.h>

typedef struct COrtSession COrtSession;
typedef struct {
  const char *name;
  const void *data;   // float or int64_t values
  int is_int64;
  const int64_t *shape;
  size_t rank;
} COrtInput;

/// Loads the library once and opens a model on one CPU thread. On failure returns NULL and fills `error`.
COrtSession *cort_open(const char *library, const char *model, char *error, size_t error_size);
/// Runs the model. Each output is copied as floats into outputs[i], which holds capacities[i] values; counts[i] receives the real number.
int cort_run(COrtSession *s, const COrtInput *inputs, size_t input_count, float *const *outputs, const size_t *capacities, size_t *counts,
             size_t output_count, char *error, size_t error_size);
/// Output names come from the model. `index` counts from 0.
const char *cort_input_name(COrtSession *s, size_t index);
const char *cort_output_name(COrtSession *s, size_t index);
void cort_close(COrtSession *s);
