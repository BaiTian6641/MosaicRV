// SPDX-License-Identifier: Apache-2.0
// Bare-metal RV64GC+B benchmark harness for Wave 17 5-Workload Stress Suite.
// Uses frozen MosaicRV benchmark protocol (`tests/benchmarks/port/bench_mmap.h`):
//   - Signature words at 0x80000400 (checked by Spike + live W4_STD RTL)
//   - Telemetry at 0x800010D8..0x800010E8 (mcycle, minstret, HPM cache counters)
//   - Exit via tohost at 0x80001000
#include "bench_mmap.h"
#include "stress_common.h"

volatile unsigned long mosaic_bench_status = 0;

// Telemetry region extension inside unused console buffer head (0x80001100..0x80001140)
#define WAVE17_HPM_BASE ((volatile uint64_t *)0x80001100UL)

static inline uint64_t read_mhpm3(void) { uint64_t v; __asm__ volatile("csrr %0, mhpmcounter3" : "=r"(v)); return v; }
static inline uint64_t read_mhpm4(void) { uint64_t v; __asm__ volatile("csrr %0, mhpmcounter4" : "=r"(v)); return v; }
static inline uint64_t read_mhpm5(void) { uint64_t v; __asm__ volatile("csrr %0, mhpmcounter5" : "=r"(v)); return v; }
static inline uint64_t read_mhpm6(void) { uint64_t v; __asm__ volatile("csrr %0, mhpmcounter6" : "=r"(v)); return v; }
static inline uint64_t read_mhpm7(void) { uint64_t v; __asm__ volatile("csrr %0, mhpmcounter7" : "=r"(v)); return v; }

// Freestanding memcpy/memset/memmove symbols in case GCC emits calls for struct copies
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

int main(void) {
  uint64_t c0 = bench_read_mcycle();
  uint64_t i0 = bench_read_minstret();
  uint64_t h3_0 = read_mhpm3();
  uint64_t h4_0 = read_mhpm4();
  uint64_t h5_0 = read_mhpm5();
  uint64_t h6_0 = read_mhpm6();
  uint64_t h7_0 = read_mhpm7();

  uint64_t sig = 0ULL;
  uint64_t wl_tag = 0ULL;
#if WAVE17_WL_ID == 1
  sig = wl_spec_like_run();
  wl_tag = 0x5731375F53504543ULL;  // "W17_SPEC"
#elif WAVE17_WL_ID == 2
  sig = wl_tar_gz_xz_run();
  wl_tag = 0x5731375F54475A58ULL;  // "W17_TGZX"
#elif WAVE17_WL_ID == 3
  sig = wl_lzma_7zip_run();
  wl_tag = 0x5731375F4C5A4D41ULL;  // "W17_LZMA"
#elif WAVE17_WL_ID == 4
  sig = wl_mem_corners_run();
  wl_tag = 0x5731375F4D454D43ULL;  // "W17_MEMC"
#elif WAVE17_WL_ID == 5
  sig = wl_net_switch_run();
  wl_tag = 0x5731375F4E455453ULL;  // "W17_NETS"
#else
#error "Unknown WAVE17_WL_ID"
#endif

  uint64_t c1 = bench_read_mcycle();
  uint64_t i1 = bench_read_minstret();
  uint64_t h3_1 = read_mhpm3();
  uint64_t h4_1 = read_mhpm4();
  uint64_t h5_1 = read_mhpm5();
  uint64_t h6_1 = read_mhpm6();
  uint64_t h7_1 = read_mhpm7();

  // Write timing & HPM telemetry (outside frozen 4-word architectural signature!)
  *(volatile uint64_t *)BENCH_TELEM_CYCLES  = c1 - c0;
  *(volatile uint64_t *)BENCH_TELEM_INSTRET = i1 - i0;
  *(volatile uint64_t *)BENCH_TELEM_ITERS   = (uint64_t)WAVE17_WL_ID;
  WAVE17_HPM_BASE[0] = h3_1 - h3_0;  // dc_hit
  WAVE17_HPM_BASE[1] = h4_1 - h4_0;  // dc_miss
  WAVE17_HPM_BASE[2] = h5_1 - h5_0;  // dc_refill
  WAVE17_HPM_BASE[3] = h6_1 - h6_0;  // dc_wb
  WAVE17_HPM_BASE[4] = h7_1 - h7_0;  // ic_miss

  // Write deterministic 4-word signature at 0x80000400 (identical on Spike & W4_STD RTL!)
  volatile uint64_t *sigp = (volatile uint64_t *)BENCH_SIGNATURE_ADDR;
  uint64_t ok_flag = (sig != 0ULL) ? 1ULL : 0ULL;
  sigp[0] = wl_tag;
  sigp[1] = sig;
  sigp[2] = ((uint64_t)WAVE17_WL_ID << 32) | ok_flag;
  sigp[3] = 0x5741564531374F4BULL;  // "WAVE17OK"

  if (sig == 0ULL) {
    mosaic_bench_status = 1;
    return 1;
  }
  mosaic_bench_status = 0;
  return 0;
}
