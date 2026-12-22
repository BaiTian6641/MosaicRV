// SPDX-License-Identifier: Apache-2.0
// Standard W3C WebAssembly harness for Wave 17 5-Workload Stress Suite.
// Exports `run_workload` returning the 64-bit golden signature (identical to Spike RV64!)
// and writes deterministic timing markers at linear memory 0x4000.
#include "stress_common.h"

#define WASM_MARKER_ADDR  ((volatile uint32_t *)0x4000u)
#define WASM_MARKER_START 0x54494D31u
#define WASM_MARKER_STOP  0x54494D32u

void *memcpy(void *dst, const void *src, size_t n) {
  uint8_t *d = (uint8_t *)dst;
  const uint8_t *s = (const uint8_t *)src;
  for (size_t i = 0; i < n; ++i) d[i] = s[i];
  return dst;
}
void *memset(void *dst, int v, size_t n) {
  uint8_t *d = (uint8_t *)dst;
  for (size_t i = 0; i < n; ++i) d[i] = (uint8_t)v;
  return dst;
}
void *memmove(void *dst, const void *src, size_t n) {
  uint8_t *d = (uint8_t *)dst;
  const uint8_t *s = (const uint8_t *)src;
  if (d < s) {
    for (size_t i = 0; i < n; ++i) d[i] = s[i];
  } else {
    for (size_t i = n; i > 0; --i) d[i - 1u] = s[i - 1u];
  }
  return dst;
}

#ifndef WAVE17_WL_ID
#define WAVE17_WL_ID 1
#endif

__attribute__((visibility("default")))
uint64_t run_workload(void) {
  *WASM_MARKER_ADDR = WASM_MARKER_START;
  uint64_t sig = 0ULL;
#if WAVE17_WL_ID == 1
  sig = wl_spec_like_run();
#elif WAVE17_WL_ID == 2
  sig = wl_tar_gz_xz_run();
#elif WAVE17_WL_ID == 3
  sig = wl_lzma_7zip_run();
#elif WAVE17_WL_ID == 4
  sig = wl_mem_corners_run();
#elif WAVE17_WL_ID == 5
  sig = wl_net_switch_run();
#else
#error "Unknown WAVE17_WL_ID"
#endif
  *WASM_MARKER_ADDR = WASM_MARKER_STOP;
  return sig;
}
