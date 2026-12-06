#include <stdint.h>
static int32_t (*saved_add)(int32_t, int32_t);
static double (*saved_sq)(double);
void ffi_store_add(int32_t (*f)(int32_t, int32_t)) { saved_add = f; }
int32_t ffi_call_add(int32_t a, int32_t b) { return saved_add(a, b); }
void ffi_store_sq(double (*f)(double)) { saved_sq = f; }
double ffi_call_sq(double x) { return saved_sq(x); }
